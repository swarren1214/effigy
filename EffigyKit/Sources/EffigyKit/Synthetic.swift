import Foundation
import simd

/// Known scenes for testing accuracy: a moving body seen by virtual cameras with known lenses,
/// whose 2D sightings carry realistic noise. The pipeline should recover the truth.
public enum Synthetic {
    public struct Scene: Sendable {
        public var tracks: [CameraTrack]
        /// True 3D position of every body point per frame.
        public var truth: [[Vec3]]
        public var fps: Double
        public var start: Double
    }

    /// A simple stand: hips at 1 m, limbs swinging, turning slowly — points in BodyPoint order.
    public static func body(at t: Double) -> [Vec3] {
        let s = Float(sin(t * 2)), c = Float(cos(t * 1.3))
        let yaw = simd_quatf(angle: Float(t) * 0.3, axis: Vec3(0, 1, 0))
        let local: [BodyPoint: Vec3] = [
            .nose: Vec3(0, 1.62, 0.1), .leftEye: Vec3(0.03, 1.66, 0.08), .rightEye: Vec3(-0.03, 1.66, 0.08),
            .leftEar: Vec3(0.07, 1.64, 0), .rightEar: Vec3(-0.07, 1.64, 0), .neck: Vec3(0, 1.48, 0),
            .leftShoulder: Vec3(0.18, 1.45, 0), .rightShoulder: Vec3(-0.18, 1.45, 0),
            .leftElbow: Vec3(0.2 + 0.05 * s, 1.17, 0.1 * s), .rightElbow: Vec3(-0.2, 1.17, -0.1 * s),
            .leftWrist: Vec3(0.22, 0.92 + 0.1 * c, 0.2 * s), .rightWrist: Vec3(-0.22, 0.92, -0.2 * s),
            .root: Vec3(0, 1.0, 0), .leftHip: Vec3(0.1, 0.96, 0), .rightHip: Vec3(-0.1, 0.96, 0),
            .leftKnee: Vec3(0.1, 0.52, 0.08 * s), .rightKnee: Vec3(-0.1, 0.52, -0.08 * s),
            .leftAnkle: Vec3(0.1, 0.08, 0), .rightAnkle: Vec3(-0.1, 0.08, 0)
        ]
        return BodyPoint.allCases.map { yaw.act(local[$0]!) }
    }

    /// `cameras` virtual 1920×1440 cameras in a ring 3.2 m out at 1.2 m high, all looking at the
    /// performer. `noisePX` of Gaussian noise; `wrongCamera` (when set) reports points 60 px off.
    public static func scene(cameras: Int, seconds: Double = 2, fps: Double = 30, noisePX: Float = 1,
                             wrongCamera: Int? = nil, seed: UInt64 = 7) -> Scene {
        var rng = SplitMix(seed: seed)
        let count = Int(seconds * fps)
        let truth = (0..<count).map { body(at: Double($0) / fps) }
        let lens = CameraLens(fx: 1450, fy: 1450, cx: 960, cy: 720, width: 1920, height: 1440)
        var tracks: [CameraTrack] = []
        for k in 0..<cameras {
            let a = Float(k) / Float(cameras) * 2 * .pi
            let eye = Vec3(3.2 * sin(a), 1.2, 3.2 * cos(a))
            let pose = BundleAdjust.lookAt(eye: eye, target: Vec3(0, 0.9, 0))
            let snap = CameraSnapshot(id: "cam\(k)", lens: lens, cameraToShared: pose)
            var frames: [KeypointFrame] = []
            for (f, pts) in truth.enumerated() {
                var kf = KeypointFrame(deviceTime: Double(f) / fps)
                for (i, p) in pts.enumerated() {
                    guard var u = snap.project(p) else { continue }
                    u += SIMD2(rng.gaussian() * noisePX, rng.gaussian() * noisePX)
                    if k == wrongCamera { u += SIMD2(60, -40) }
                    kf.body[i] = SIMD3(u.x, u.y, 0.9)
                }
                frames.append(kf)
            }
            // The camera's own world is the shared space here (calibration = identity) and it
            // doesn't move, so its path is one pose repeated.
            let path = CameraPath(times: [0, seconds + 1], transforms: [pose, pose])
            tracks.append(CameraTrack(deviceID: "cam\(k)", lens: lens, clock: .identity, path: path,
                                      calibration: .uncalibrated("cam\(k)"), keypoints: frames))
        }
        return Scene(tracks: tracks, truth: truth, fps: fps, start: 0)
    }

    /// Small deterministic random numbers for repeatable tests.
    public struct SplitMix {
        var state: UInt64
        public init(seed: UInt64) { state = seed }
        public mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        public mutating func uniform() -> Float { Float(next() >> 11) / Float(1 << 53) }
        public mutating func gaussian() -> Float {
            let u1 = max(1e-7, uniform()), u2 = uniform()
            return sqrt(-2 * log(u1)) * cos(2 * .pi * u2)
        }
    }
}
