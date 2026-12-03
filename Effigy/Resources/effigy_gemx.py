#!/usr/bin/env python
"""Effigy's bridge to NVIDIA GEM-X (https://github.com/NVlabs/GEM-X).

Runs GEM-X Body Motion over one camera's recording and writes every frame's joints in that
camera's own space, for Effigy to place in the room with the camera movement the phone recorded.
Run it with the Python of a GEM-X checkout:

    <gem-x>/.venv/bin/python effigy_gemx.py --job job.json --output out.json --gemx <gem-x>

job.json (written by Effigy; only "video" is required):
    video            path of the recording
    start, duration  seconds of it to process (default: all of it)
    videoStart       device time of the video's first frame
    fx, fy, cx, cy   the lens, in pixels of the recorded (sensor-oriented) video
    width, height    of that video
    displayRotation  degrees to turn the video clockwise so the performer is upright (0/90/180/270)
    times            device times of the camera samples below
    rotations        per sample, the camera's 3x3 rotation, row-major, camera-to-world, ARKit axes
                     (camera: x right, y up, looking down -z)

out.json: fps, firstFrameTime (device time of frame 0), jointNames, and frames: one flat
x,y,z list per frame, metres, in the camera's ARKit axes (so z is negative in front of it).

GEM-X handles at most 60 seconds at once, so longer recordings are processed in overlapping
pieces and blended across each overlap.
"""
import argparse
import json
import math
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import numpy as np

FPS = 30.0
PIECE = 58.0     # seconds per piece (GEM-X's limit is 60)
OVERLAP = 2.0    # seconds shared by neighbouring pieces
FLIP = np.diag([1.0, -1.0, -1.0])   # ARKit camera axes <-> OpenCV camera axes


def say(fraction, message):
    print(f"PROGRESS {fraction:.3f} {message}", flush=True)


def turn(degrees):
    """Rz for a clockwise image turn (OpenCV axes), and the ffmpeg filter that makes it."""
    degrees = int(round(degrees)) % 360
    if degrees not in (0, 90, 180, 270):
        raise ValueError("displayRotation must be 0, 90, 180 or 270")
    a = math.radians(degrees)
    rz = np.array([[math.cos(a), -math.sin(a), 0], [math.sin(a), math.cos(a), 0], [0, 0, 1]]).round()
    return degrees, rz, {0: None, 90: "transpose=1", 180: "hflip,vflip", 270: "transpose=2"}[degrees]


def turned_intrinsics(job, degrees):
    """The lens matrix of the upright image, or None when the job has no lens."""
    if not all(k in job for k in ("fx", "fy", "cx", "cy", "width", "height")):
        return None
    fx, fy, cx, cy, w, h = (float(job[k]) for k in ("fx", "fy", "cx", "cy", "width", "height"))
    if degrees == 90:
        fx, fy, cx, cy = fy, fx, h - cy, cx
    elif degrees == 180:
        cx, cy = w - cx, h - cy
    elif degrees == 270:
        fx, fy, cx, cy = fy, fx, cy, w - cx
    return [[fx, 0, cx], [0, fy, cy], [0, 0, 1]]


def pieces(start, duration):
    """(start, duration) of each piece covering the interval."""
    if duration <= 60:
        return [(start, duration)]
    out, t, end = [], start, start + duration
    while t < end - 1e-6:
        out.append((t, min(PIECE, end - t)))
        if t + PIECE >= end:
            break
        t += PIECE - OVERLAP
    return out


def blend(parts):
    """Joins pieces [(first frame index, array[T, J, 3])], cross-fading where they overlap."""
    total = max(first + len(a) for first, a in parts)
    out = np.zeros((total,) + parts[0][1].shape[1:])
    weight = np.zeros(total)
    for first, a in parts:
        n = len(a)
        w = np.ones(n)
        ramp = int(round(OVERLAP * FPS))
        if first > 0 and n > ramp:
            w[:ramp] = (np.arange(ramp) + 1) / (ramp + 1)
        if first + n < total and n > ramp:
            w[-ramp:] = np.minimum(w[-ramp:], (np.arange(ramp, 0, -1)) / (ramp + 1))
        out[first:first + n] += a * w[:, None, None]
        weight[first:first + n] += w
    return out / np.maximum(weight, 1e-9)[:, None, None]


def camera_rotations(job, rz, frame_times):
    """R_w2c (OpenCV, upright image) for each frame time, or None for a camera that didn't move."""
    times, rotations = job.get("times"), job.get("rotations")
    if not times or not rotations:
        return None
    times = np.asarray(times, dtype=np.float64)
    c2w = np.asarray(rotations, dtype=np.float64).reshape(-1, 3, 3)
    idx = np.clip(np.searchsorted(times, frame_times), 1, len(times) - 1)
    idx = np.where(np.abs(times[idx - 1] - frame_times) <= np.abs(times[idx] - frame_times), idx - 1, idx)
    return (rz @ FLIP @ np.transpose(c2w[idx], (0, 2, 1))).astype(np.float32)


def joint_names(geometry):
    body = geometry.body_model
    for obj in (body, getattr(body, "runtime", None), getattr(body, "model", None), getattr(body, "soma", None),
                getattr(body, "layer", None)):
        names = getattr(obj, "public_joint_names", None) if obj is not None else None
        if names is not None:
            return [str(n) for n in names]
    for _, module in body.named_modules():
        names = getattr(module, "public_joint_names", None)
        if names is not None:
            return [str(n) for n in names]
    raise RuntimeError("Couldn't read the SOMA joint names from GEM-X")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--job", required=True)
    ap.add_argument("--output", required=True)
    ap.add_argument("--gemx", required=True, help="the GEM-X checkout, with weights/ and assets/soma/")
    ap.add_argument("--device", default="auto", help="auto, mps, cuda or cpu")
    args = ap.parse_args()

    began = time.time()
    job = json.loads(Path(args.job).read_text())
    gemx = Path(args.gemx).expanduser().resolve()
    # GEM-X calls plain "ffmpeg"; the checkout's virtual environment has one.
    os.environ["PATH"] = f"{Path(sys.executable).parent}{os.pathsep}{os.environ.get('PATH', '')}"
    os.environ.setdefault("PYTORCH_ENABLE_MPS_FALLBACK", "1")

    import torch
    from gem.inference.body_video import build_body_conditions, load_body_video_config
    from gem.inference.motion import load_predictor, run_motion
    from gem.inference.video import VideoFrames, _metadata, normalize_video
    from gem.motion.geometry import MotionGeometry

    device = args.device
    if device == "auto":
        device = "mps" if torch.backends.mps.is_available() else "cuda" if torch.cuda.is_available() else "cpu"

    video = Path(job["video"]).expanduser().resolve()
    length = float(_metadata(video)["duration"])
    start = max(0.0, float(job.get("start", 0.0)))
    duration = min(float(job.get("duration") or length), length - start)
    if duration <= 0:
        raise ValueError("Nothing to process: the start is past the end of the video")
    degrees, rz, vf = turn(job.get("displayRotation", 0))
    intrinsics = turned_intrinsics(job, degrees)
    video_start = float(job.get("videoStart", 0.0))

    config = load_body_video_config(gemx / "weights" / "body_video_native77.yaml")
    todo = pieces(start, duration)
    parts, stages = [], {}

    def timed(name, t0):
        stages[name] = stages.get(name, 0.0) + time.time() - t0

    for k, (p_start, p_duration) in enumerate(todo):
        base, span = k / len(todo), 1.0 / len(todo)

        def progress(message, base=base, span=span):
            steps = ("Detect", "Extracting native77", "Estimating camera", "Extracting frozen")
            done = next((i for i, s in enumerate(steps) if message.startswith(s)), 0)
            say(base + span * (0.05 + 0.2 * done), message)

        with tempfile.TemporaryDirectory(prefix="effigy-gemx-") as tmp:
            tmp = Path(tmp)
            source, s, d = video, p_start, p_duration
            t0 = time.time()
            if vf is not None:
                # Turn the picture upright first: GEM-X expects a standing person to look upright.
                source = tmp / "upright.mp4"
                subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
                                "-ss", f"{p_start:.6f}", "-i", str(video), "-t", f"{p_duration:.6f}",
                                "-map", "0:v:0", "-vf", vf, "-c:v", "libx264", "-preset", "veryfast",
                                "-crf", "14", "-an", str(source)], check=True)
                s, d = 0.0, None
            say(base + span * 0.02, "Preparing the video")
            meta = normalize_video(source, tmp / "normalized.mp4", start=s, duration=d)
            timed("video", t0)
            with VideoFrames(tmp / "normalized.mp4") as frames:
                count = len(frames)
                frame_times = video_start + p_start + np.arange(count) / FPS
                rotations = camera_rotations(job, rz, frame_times)
                camera = {"mode": "static"}
                if rotations is not None:
                    np.save(tmp / "rotations.npy", rotations)
                    camera = {"mode": "provided", "rotations": str(tmp / "rotations.npy")}
                if intrinsics is not None:
                    camera["intrinsics"] = intrinsics
                config["camera"] = camera
                t0 = time.time()
                sequence, _tracks, _camera = build_body_conditions(frames, config, device=device, progress=progress)
                timed("features", t0)
            del meta

        # The temporal network is small, and its timeline is float64, which Apple's GPU can't hold.
        say(base + span * 0.9, "Predicting the motion")
        t0 = time.time()
        predictor = load_predictor(config["motion"]["checkpoint"], config["motion"],
                                   stats_path=config["motion"].get("stats"), device="cpu")
        result = run_motion(predictor, sequence, device="cpu")
        del predictor
        timed("motion", t0)

        t0 = time.time()
        geometry = MotionGeometry(str(gemx / "assets" / "soma"), device="cpu")
        joints = geometry(result["pred_soma_params_incam"])["joints"]
        joints = joints.reshape(-1, joints.shape[-2], 3).double().numpy()[:count]
        names = joint_names(geometry)
        timed("skeleton", t0)
        # The body model names a "Root" that the returned joints leave out.
        if len(names) == joints.shape[1] + 1 and names[0] == "Root":
            names = names[1:]
        if len(names) != joints.shape[1]:
            raise RuntimeError(f"GEM-X returned {joints.shape[1]} joints but names {len(names)}")
        # A cheap check that names and joints still line up: eyes sit a few centimetres apart.
        eyes = np.linalg.norm(joints[:, names.index("LeftEye")] - joints[:, names.index("RightEye")], axis=-1)
        if not 0.03 < float(np.median(eyes)) < 0.10:
            raise RuntimeError(f"GEM-X's joint order isn't the one Effigy expects (eyes {np.median(eyes):.3f} m apart)")
        # Upright OpenCV camera -> the recorded video's camera, ARKit axes.
        parts.append((int(round((p_start - start) * FPS)), joints @ rz @ FLIP))

    merged = blend(parts)
    out = {
        "version": 1,
        "fps": FPS,
        "firstFrameTime": video_start + start,
        "jointNames": names,
        "frames": [[round(float(v), 5) for v in f.reshape(-1)] for f in merged],
        "device": device,
        "seconds": round(time.time() - began, 2),
        "stages": {k: round(v, 2) for k, v in stages.items()},
    }
    Path(args.output).write_text(json.dumps(out))
    say(1.0, f"Done: {len(merged)} frames in {out['seconds']} s")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:   # one clear line for Effigy to show
        print(f"EFFIGY_ERROR: {error}", flush=True)
        raise
