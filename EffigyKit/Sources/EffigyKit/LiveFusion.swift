import Foundation
import simd

/// Live pipeline on the Mac: keeps each device's latest frame, fuses whatever arrived within the
/// last 50 ms, filters it and solves the skeleton. Not thread-safe: call from one queue.
public final class LiveFusion {
    public struct Output: Sendable {
        public var pose: Pose
        public var frame: SolvedFrame
        public var confidence: Float
        public var rejected: [String]
        public var weakJoints: [String: [TrackedJoint]]
        public var macTime: Double
        public var contributingDevices: Int
    }

    private struct Latest {
        var frame: SkeletonFrame
        var macTime: Double
    }

    private var latest: [String: Latest] = [:]
    private var filter = PoseFilter()
    private var previousPose: Pose?
    private var previousSolve: SolvedFrame?
    public var rest: RestSkeleton?
    public var calibrations: [String: DeviceCalibration] = [:]
    /// Per device trust (Mac webcams lower than phones).
    public var trust: [String: Float] = [:]
    public var window: Double = 0.05

    public init() {}

    public func reset() {
        latest.removeAll()
        filter = PoseFilter()
        previousPose = nil
        previousSolve = nil
    }

    public func remove(device: String) { latest[device] = nil }

    /// Adds a frame and returns the new fused output (nil until a body is seen).
    public func add(_ frame: SkeletonFrame, device: String, macTime: Double) -> Output? {
        latest[device] = Latest(frame: frame, macTime: macTime)
        let now = macTime
        var obs: [CameraObservation] = []
        for (id, l) in latest where now - l.macTime <= window && l.frame.bodyDetected {
            let m = calibrations[id]?.worldToShared ?? matrix_identity_float4x4
            obs.append(CameraObservation(deviceID: id, pose: l.frame.pose.transformed(by: m),
                                         cameraPosition: m.transformPoint(l.frame.cameraTransform.translation),
                                         trust: trust[id] ?? 1))
        }
        guard let fused = Fusion.fuse(obs, reference: previousPose) else { return nil }
        let smooth = filter.filter(fused.pose, time: now)
        previousPose = smooth
        if rest == nil || (rest?.pelvisHeight ?? 0) < 0.3 {
            rest = SkeletonSolver.measureRest(from: [smooth])
        }
        var solved = SkeletonSolver.solve(pose: smooth, rest: rest!, rootMotion: false, previous: previousSolve)
        // Phase E: filter joint angles (not positions), so limbs keep their lengths and turn
        // smoothly; quick moves get through, small jitter doesn't.
        if let prev = previousSolve, prev.localRotations.count == solved.localRotations.count {
            for i in solved.localRotations.indices {
                let a = prev.localRotations[i], b = solved.localRotations[i]
                let angle = 2 * acos(min(1, abs(simd_dot(a.vector, b.vector))))
                let alpha = min(1, 0.3 + angle / 0.35)
                solved.localRotations[i] = simd_slerp(a, b, alpha).normalized
            }
            solved.worldPositions = SkeletonSolver.forwardKinematics(solved, rest: rest!)
        }
        previousSolve = solved
        return Output(pose: smooth, frame: solved, confidence: fused.confidence, rejected: fused.rejected,
                      weakJoints: fused.weakJoints, macTime: now, contributingDevices: obs.count)
    }
}
