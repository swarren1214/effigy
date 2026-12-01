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
                                   cameraPosition: m.transformPoint(l.frame.cameraTransform.translation)))
        }
        guard let fused = Fusion.fuse(obs, reference: previousPose) else { return nil }
        let smooth = filter.filter(fused.pose, time: now)
        previousPose = smooth
        if rest == nil || (rest?.pelvisHeight ?? 0) < 0.3 {
            rest = SkeletonSolver.measureRest(from: [smooth])
        }
        let solved = SkeletonSolver.solve(pose: smooth, rest: rest!, rootMotion: false, previous: previousSolve)
        previousSolve = solved
        return Output(pose: smooth, frame: solved, confidence: fused.confidence, rejected: fused.rejected,
                      weakJoints: fused.weakJoints, macTime: now, contributingDevices: obs.count)
    }
}
