import Foundation

/// Drops approved takes into the Unreal project, next to a Python script that imports them.
///
///   <Project>/Effigy/Inbox/<Session>/<Asset>.glb
///   <Project>/Effigy/import_effigy.py      (Tools → Execute Python Script… in Unreal)
///
/// The Inbox sits outside Content/ on purpose, so Unreal never auto-imports half-written files.
public enum UnrealInbox {
    public enum InboxError: LocalizedError {
        case noProject
        public var errorDescription: String? { "Choose your Unreal project in Settings first." }
    }

    /// The folder that holds the .uproject, from a path to the .uproject or its folder.
    public static func projectFolder(_ path: String) -> URL? {
        guard !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        if url.pathExtension == "uproject" { return url.deletingLastPathComponent() }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        return url
    }

    /// Extra files that travel with a take.
    public struct Extras: Sendable {
        /// Dialogue WAV recorded on the Mac.
        public var audio: URL?
        /// Seconds from body frame 0 to the start of the audio (negative = audio starts earlier).
        public var audioOffset: Double
        /// Live Link Face slate and take, so the face can be found and lined up in Unreal.
        public var faceSlate: String?
        public var faceTake: Int?
        public var wallClockStart: Date?

        public init(audio: URL? = nil, audioOffset: Double = 0, faceSlate: String? = nil, faceTake: Int? = nil, wallClockStart: Date? = nil) {
            self.audio = audio; self.audioOffset = audioOffset; self.faceSlate = faceSlate; self.faceTake = faceTake
            self.wallClockStart = wallClockStart
        }
    }

    @discardableResult
    public static func send(_ take: ProcessedTake, assetName: String, session: String, projectPath: String,
                            extras: Extras = Extras()) throws -> URL {
        guard let project = projectFolder(projectPath) else { throw InboxError.noProject }
        let root = project.appendingPathComponent("Effigy", isDirectory: true)
        let folder = root.appendingPathComponent("Inbox", isDirectory: true)
            .appendingPathComponent(safeName(session), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fm = FileManager.default

        // Sidecar first, audio second, the .glb last: the import script keys off the .glb, so it
        // never sees a take whose companions are still being written.
        var sidecar: [String: Any] = [
            "asset": assetName, "fps": take.fps, "frames": take.frames.count,
            "audioOffsetSeconds": extras.audioOffset
        ]
        if extras.audio != nil { sidecar["audio"] = "\(assetName).wav" }
        if let s = extras.faceSlate { sidecar["faceSlate"] = s }
        if let t = extras.faceTake { sidecar["faceTake"] = t }
        if let d = extras.wallClockStart { sidecar["wallClockStart"] = ISO8601DateFormatter().string(from: d) }
        try JSONSerialization.data(withJSONObject: sidecar, options: [.prettyPrinted, .sortedKeys])
            .write(to: folder.appendingPathComponent("\(assetName).json"))
        if let audio = extras.audio, fm.fileExists(atPath: audio.path) {
            let dest = folder.appendingPathComponent("\(assetName).wav")
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.copyItem(at: audio, to: dest)
        }

        let tmp = folder.appendingPathComponent(".\(assetName).glb.partial")
        let out = folder.appendingPathComponent("\(assetName).glb")
        try GLBWriter.data(for: take, name: assetName).write(to: tmp)
        if fm.fileExists(atPath: out.path) { try fm.removeItem(at: out) }
        try fm.moveItem(at: tmp, to: out)
        try importScript.write(to: root.appendingPathComponent("import_effigy.py"), atomically: true, encoding: .utf8)
        return out
    }

    public static func safeName(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        return String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
    }

    public static let importScript = #"""
"""
Imports Effigy takes into this Unreal project.

Run in Unreal: Tools > Execute Python Script... and pick this file.
Needs the Python Editor Script Plugin (on by default in UE5).

- Every .glb in Effigy/Inbox/<Session>/ that hasn't been imported yet goes to
  /Game/Effigy/<Session>/. The first import creates the Effigy skeleton; later takes reuse it
  when this engine version allows, so all takes share the first take's skeleton.
- Bones are named like the UE5 Mannequin, so Unreal's IK Retargeter auto-maps them onto Manny,
  Quinn and MetaHumans (right-click an animation > Retarget Animations).
- When a take has dialogue (<Asset>.wav) it's imported too, and a Level Sequence
  LS_<Asset> is built with the body animation and the audio lined up. The face (from Live Link
  Face / MetaHuman Animator) is added to that Sequence after MetaHuman Animator processes it;
  the slate and take to look for are in the Sequence's folder report.
- Writes effigy_import_report.json next to this script. Safe to run again.
"""
import json
import os

import unreal

HERE = os.path.dirname(os.path.abspath(__file__))
INBOX = os.path.join(HERE, "Inbox")
STATE = os.path.join(HERE, "imported.json")
DEST_ROOT = "/Game/Effigy"

report = {"imported": [], "skipped": [], "errors": []}
done = {}
if os.path.exists(STATE):
    with open(STATE) as fh:
        done = json.load(fh)


def find_skeleton():
    path = done.get("__skeleton__")
    if path and unreal.EditorAssetLibrary.does_asset_exist(path.split(".")[0]):
        return unreal.EditorAssetLibrary.load_asset(path.split(".")[0])
    return None


def make_task(path, dest, skeleton):
    task = unreal.AssetImportTask()
    task.filename = path
    task.destination_path = dest
    task.automated = True
    task.replace_existing = True
    task.save = True
    if skeleton is not None:
        # Reuse the shared skeleton when the Interchange pipeline exposes it (UE 5.3+).
        try:
            pipeline = unreal.InterchangeGenericAssetsPipeline()
            props = pipeline.get_editor_property("common_skeletal_meshes_and_animations_properties")
            props.set_editor_property("skeleton", skeleton)
            props.set_editor_property("import_only_animations", True)
            task.set_editor_property("options", pipeline)
        except Exception as e:
            report["errors"].append("Couldn't reuse the shared skeleton (%s); importing with its own." % e)
    return task


def first_of(paths, cls):
    for p in paths:
        asset = unreal.EditorAssetLibrary.load_asset(p)
        if isinstance(asset, cls):
            return asset
    return None


def import_audio(path, dest):
    task = unreal.AssetImportTask()
    task.filename = path
    task.destination_path = dest
    task.automated = True
    task.replace_existing = True
    task.save = True
    asset_tools.import_asset_tasks([task])
    return first_of(list(task.get_editor_property("imported_object_paths") or []), unreal.SoundWave)


def build_sequence(name, dest, anim, sound, info):
    """LS_<name> with the body animation on a spawned Effigy mesh and the dialogue on an audio track."""
    fps = int(round(info.get("fps", 60)))
    frames = int(info.get("frames", 0))
    seq_path = dest + "/Sequences"
    unreal.EditorAssetLibrary.make_directory(seq_path)
    full = seq_path + "/LS_" + name
    if unreal.EditorAssetLibrary.does_asset_exist(full):
        unreal.EditorAssetLibrary.delete_asset(full)
    seq = asset_tools.create_asset("LS_" + name, seq_path, unreal.LevelSequence, unreal.LevelSequenceFactoryNew())
    seq.set_display_rate(unreal.FrameRate(fps, 1))
    offset = int(round(info.get("audioOffsetSeconds", 0.0) * fps))
    start = min(0, offset)
    end = frames
    if sound is not None:
        end = max(end, offset + int(sound.get_editor_property("duration") * fps))
    seq.set_playback_start(start)
    seq.set_playback_end(max(end, start + 1))

    mesh_path = done.get("__mesh__")
    mesh = unreal.EditorAssetLibrary.load_asset(mesh_path.split(".")[0]) if mesh_path else None
    if mesh is not None and anim is not None:
        binding = seq.add_spawnable_from_instance(mesh)
        track = binding.add_track(unreal.MovieSceneSkeletalAnimationTrack)
        section = track.add_section()
        section.set_range(0, max(frames, 1))
        params = section.get_editor_property("params")
        params.set_editor_property("animation", anim)
        section.set_editor_property("params", params)
    if sound is not None:
        add_track = getattr(seq, "add_track", None) or getattr(seq, "add_master_track")
        audio = add_track(unreal.MovieSceneAudioTrack)
        a = audio.add_section()
        a.set_sound(sound)
        a.set_range(offset, offset + int(sound.get_editor_property("duration") * fps))
    unreal.EditorAssetLibrary.save_loaded_asset(seq)
    return seq.get_path_name()


def first_skeleton_from(paths):
    for p in paths:
        asset = unreal.EditorAssetLibrary.load_asset(p)
        if isinstance(asset, unreal.SkeletalMesh):
            return asset.get_editor_property("skeleton")
    return None


asset_tools = unreal.AssetToolsHelpers.get_asset_tools()
skeleton = find_skeleton()

for session in sorted(os.listdir(INBOX)) if os.path.isdir(INBOX) else []:
    folder = os.path.join(INBOX, session)
    if not os.path.isdir(folder):
        continue
    for name in sorted(os.listdir(folder)):
        if not name.endswith(".glb") or name.startswith("."):
            continue
        path = os.path.join(folder, name)
        key = session + "/" + name
        stamp = os.path.getmtime(path)
        if done.get(key) == stamp:
            report["skipped"].append(key)
            continue
        dest = DEST_ROOT + "/" + session
        task = make_task(path, dest, skeleton)
        asset_tools.import_asset_tasks([task])
        paths = list(task.get_editor_property("imported_object_paths") or [])
        if not paths:
            report["errors"].append("Nothing imported from " + key)
            continue
        if skeleton is None:
            skeleton = first_skeleton_from(paths)
            if skeleton is not None:
                done["__skeleton__"] = skeleton.get_path_name()
        mesh = first_of(paths, unreal.SkeletalMesh)
        if mesh is not None and not done.get("__mesh__"):
            done["__mesh__"] = mesh.get_path_name()
        entry = {"file": key, "assets": paths}

        # Companions: dialogue and the sidecar describing how to line things up.
        stem = name[:-4]
        info = {}
        sidecar = os.path.join(folder, stem + ".json")
        if os.path.exists(sidecar):
            with open(sidecar) as fh:
                info = json.load(fh)
        try:
            sound = None
            wav = os.path.join(folder, stem + ".wav")
            if os.path.exists(wav):
                sound = import_audio(wav, dest + "/Audio")
            anim = first_of(paths, unreal.AnimSequence)
            entry["sequence"] = build_sequence(stem, dest, anim, sound, info)
            if info.get("faceSlate"):
                entry["face"] = "Live Link Face slate %s take %s" % (info.get("faceSlate"), info.get("faceTake"))
        except Exception as e:
            report["errors"].append("Sequence for %s: %s" % (key, e))

        done[key] = stamp
        report["imported"].append(entry)

with open(STATE, "w") as fh:
    json.dump(done, fh, indent=1)
with open(os.path.join(HERE, "effigy_import_report.json"), "w") as fh:
    json.dump(report, fh, indent=1)
unreal.log("[Effigy] Imported %d, skipped %d, %d problems. Report: effigy_import_report.json"
           % (len(report["imported"]), len(report["skipped"]), len(report["errors"])))
"""#
}
