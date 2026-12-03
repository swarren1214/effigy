import Foundation
import simd

/// The hand-off between Effigy and NVIDIA GEM-X, which reads a body from one camera's video
/// (One-to-One Shot Plan, S3). Effigy writes a `Job`, the bridge script (`effigy_gemx.py`,
/// run with a GEM-X checkout's Python) writes an `Output`, and `frames` turns that into the
/// same skeleton frames a phone records, placed in the room with the camera movement the
/// phone tracked.
public enum GemX {

    /// What the bridge script needs to know about one camera's recording.
    public struct Job: Codable, Sendable, Equatable {
        public var video: String
        public var start: Double
        public var duration: Double
        /// Device time of the video's first frame.
        public var videoStart: Double
        public var fx: Float, fy: Float, cx: Float, cy: Float
        public var width: Int, height: Int
        /// Degrees to turn the video clockwise so the performer is upright.
        public var displayRotation: Double
        /// Device times of the camera samples.
        public var times: [Double]
        /// Per sample, the camera's rotation: 9 numbers, row-major, camera-to-world, ARKit axes.
        public var rotations: [[Float]]
    }

    /// What the bridge script found.
    public struct Output: Codable, Sendable, Equatable {
        public var version: Int
        public var fps: Double
        /// Device time of frame 0.
        public var firstFrameTime: Double
        public var jointNames: [String]
        /// Per frame, x, y, z for every joint in `jointNames` order: metres, in the camera's
        /// own space (x right, y up, looking down -z).
        public var frames: [[Float]]
        public var device: String?
        public var seconds: Double?

        public init(version: Int = 1, fps: Double, firstFrameTime: Double, jointNames: [String], frames: [[Float]],
                    device: String? = nil, seconds: Double? = nil) {
            self.version = version; self.fps = fps; self.firstFrameTime = firstFrameTime
            self.jointNames = jointNames; self.frames = frames; self.device = device; self.seconds = seconds
        }
    }

    /// The job for a camera's recording. `path` is what the phone recorded with it (its camera
    /// movement); `duration` is the video's length in seconds.
    public static func job(video: URL, info: CameraInfo, path: [SkeletonFrame], duration: Double, start: Double = 0) -> Job {
        // One camera sample per recorded frame is far more than the 30 a second GEM-X uses.
        var times: [Double] = []
        var rotations: [[Float]] = []
        var last = -Double.infinity
        for f in path where f.deviceTime - last >= 1.0 / 61 {
            last = f.deviceTime
            let m = f.cameraTransform
            times.append(f.deviceTime)
            rotations.append([m.columns.0.x, m.columns.1.x, m.columns.2.x,
                              m.columns.0.y, m.columns.1.y, m.columns.2.y,
                              m.columns.0.z, m.columns.1.z, m.columns.2.z])
        }
        return Job(video: video.path, start: start, duration: duration, videoStart: info.videoStart,
                   fx: info.fx, fy: info.fy, cx: info.cx, cy: info.cy, width: info.width, height: info.height,
                   displayRotation: info.displayRotation, times: times, rotations: rotations)
    }

    public enum ImportError: Error, LocalizedError {
        case noFrames
        case missingJoints([String])

        public var errorDescription: String? {
            switch self {
            case .noFrames: return "GEM-X found no frames with a body."
            case .missingJoints(let names): return "GEM-X's skeleton is missing \(names.joined(separator: ", "))."
            }
        }
    }

    /// GEM-X's body model joints (SOMA) that Effigy reads.
    static let needed = ["Hips", "Spine1", "Spine2", "Chest", "Neck1", "Neck2", "Head", "LeftEye", "RightEye",
                         "LeftShoulder", "LeftArm", "LeftForeArm", "LeftHand", "LeftHandMiddle1",
                         "RightShoulder", "RightArm", "RightForeArm", "RightHand", "RightHandMiddle1",
                         "LeftLeg", "LeftShin", "LeftFoot", "LeftToeBase", "LeftToeEnd",
                         "RightLeg", "RightShin", "RightFoot", "RightToeBase", "RightToeEnd"]

    /// One Effigy joint from GEM-X's joints. The two skeletons name the limbs differently
    /// (SOMA's "LeftLeg" is the thigh) and divide the spine and neck differently, so those are
    /// read off the same curve at the place ARKit puts each joint.
    static func position(_ joint: TrackedJoint, _ p: (String) -> Vec3) -> Vec3 {
        func along(_ names: [String], _ fraction: Float) -> Vec3 {
            let pts = names.map(p)
            var lengths: [Float] = []
            for i in 1..<pts.count { lengths.append(simd_length(pts[i] - pts[i - 1])) }
            var remaining = fraction * lengths.reduce(0, +)
            for (i, l) in lengths.enumerated() {
                if remaining <= l || i == lengths.count - 1 {
                    return pts[i] + (pts[i + 1] - pts[i]) * (l > 1e-6 ? min(1, remaining / l) : 0)
                }
                remaining -= l
            }
            return pts[0]
        }
        let spine = ["Hips", "Spine1", "Spine2", "Chest", "Neck1"]
        let neck = ["Neck1", "Neck2", "Head"]
        switch joint {
        case .hips: return p("Hips")
        // ARKit's spine_1…7 run evenly from the hips to the base of the neck.
        case .spine2: return along(spine, 2.0 / 8)
        case .spine3: return along(spine, 3.0 / 8)
        case .spine4: return along(spine, 4.0 / 8)
        case .spine5: return along(spine, 5.0 / 8)
        case .spine7: return along(spine, 7.0 / 8)
        case .neck1: return p("Neck1")
        case .neck3: return along(neck, 0.5)
        case .neck4: return along(neck, 0.75)
        case .head: return p("Head")
        case .leftEye: return p("LeftEye")
        case .rightEye: return p("RightEye")
        case .leftShoulder: return p("LeftShoulder")
        case .leftArm: return p("LeftArm")
        case .leftForearm: return p("LeftForeArm")
        case .leftHand: return p("LeftHand")
        case .leftHandMid: return p("LeftHandMiddle1")
        case .rightShoulder: return p("RightShoulder")
        case .rightArm: return p("RightArm")
        case .rightForearm: return p("RightForeArm")
        case .rightHand: return p("RightHand")
        case .rightHandMid: return p("RightHandMiddle1")
        case .leftUpLeg: return p("LeftLeg")
        case .leftLeg: return p("LeftShin")
        case .leftFoot: return p("LeftFoot")
        case .leftToes: return p("LeftToeBase")
        case .leftToesEnd: return p("LeftToeEnd")
        case .rightUpLeg: return p("RightLeg")
        case .rightLeg: return p("RightShin")
        case .rightFoot: return p("RightFoot")
        case .rightToes: return p("RightToeBase")
        case .rightToesEnd: return p("RightToeEnd")
        }
    }

    /// GEM-X's result as skeleton frames in the phone's own ARKit space, exactly like the
    /// frames the phone records: each frame's body is placed with the camera transform the
    /// phone tracked at that moment.
    public static func frames(from output: Output, info: CameraInfo, path: CameraPath) throws -> [SkeletonFrame] {
        var index: [String: Int] = [:]
        for (i, n) in output.jointNames.enumerated() { index[n] = i }
        let missing = needed.filter { index[$0] == nil }
        guard missing.isEmpty else { throw ImportError.missingJoints(missing) }
        let w = Float(max(1, info.width)), h = Float(max(1, info.height))
        var result: [SkeletonFrame] = []
        for (k, flat) in output.frames.enumerated() {
            guard flat.count >= output.jointNames.count * 3 else { continue }
            let t = output.firstFrameTime + Double(k) / output.fps
            guard let camera = path.transform(at: t) else { continue }
            func cam(_ name: String) -> Vec3 {
                let i = index[name]! * 3
                return Vec3(flat[i], flat[i + 1], flat[i + 2])
            }
            var positions: [Vec3] = [], tracked: [Bool] = [], image: [SIMD2<Float>] = []
            for j in TrackedJoint.allCases {
                let c = position(j, cam)
                let ok = c.x.isFinite && c.y.isFinite && c.z.isFinite && c.z < -0.05
                let world = camera * SIMD4<Float>(c.x, c.y, c.z, 1)
                positions.append(Vec3(world.x, world.y, world.z))
                tracked.append(ok)
                // Normalised in the picture as it's held, like the phone's own frames.
                let px = info.pixel(ofCameraPoint: c) ?? SIMD2(info.cx, info.cy)
                let u = px.x / w, v = px.y / h
                switch info.displayRotation {
                case 90: image.append(SIMD2(1 - v, u))
                case 180: image.append(SIMD2(1 - u, 1 - v))
                case 270: image.append(SIMD2(v, 1 - u))
                default: image.append(SIMD2(u, v))
                }
            }
            let seen = tracked.filter { $0 }.count
            result.append(SkeletonFrame(seq: UInt32(k), deviceTime: t, pose: Pose(positions: positions, tracked: tracked),
                                        imagePoints: image, cameraTransform: camera, bodyDetected: seen > TrackedJoint.count / 2))
        }
        guard result.contains(where: \.bodyDetected) else { throw ImportError.noFrames }
        return result
    }

    /// Writes frames as a `.joints` file.
    public static func write(_ frames: [SkeletonFrame], to url: URL) throws {
        var data = JointsFile.header()
        for f in frames { data.append(JointsFile.record(f)) }
        try data.write(to: url, options: .atomic)
    }
}
