import Foundation
import simd

/// One device's view of the performer at one moment, already in the shared (calibrated) space.
public struct CameraObservation: Sendable {
    public var deviceID: String
    public var pose: Pose
    public var cameraPosition: Vec3
    /// How much to trust this camera (1 = a phone; Mac webcams start lower).
    public var trust: Float

    public init(deviceID: String, pose: Pose, cameraPosition: Vec3, trust: Float = 1) {
        self.deviceID = deviceID
        self.pose = pose
        self.cameraPosition = cameraPosition
        self.trust = trust
    }
}

public struct FusionResult: Sendable {
    public var pose: Pose
    /// 0…1: how strongly the devices agreed and how much of the body was tracked.
    public var confidence: Float
    /// Devices left out this frame because their skeleton faced the wrong way or swapped sides.
    public var rejected: [String]
    /// Per device: joints that device could not see well this frame (for live-wall warnings).
    public var weakJoints: [String: [TrackedJoint]]
}

public enum Fusion {

    /// Merges several devices' poses of the same moment into one.
    /// - Parameter reference: the previous fused pose, used to catch side swaps when only two
    ///   devices are present (with three or more the majority decides).
    public static func fuse(_ observations: [CameraObservation], reference: Pose?) -> FusionResult? {
        let usable = observations.filter { $0.pose.tracked.contains(true) }
        guard !usable.isEmpty else { return nil }
        if usable.count == 1 {
            let o = usable[0]
            let tracked = Float(o.pose.tracked.filter { $0 }.count) / Float(TrackedJoint.count)
            return FusionResult(pose: o.pose, confidence: tracked, rejected: [], weakJoints: [:])
        }

        // 1. Reject mirrored or backwards skeletons. The consensus "leftward" vector is the
        //    median over devices (or the previous fused pose when there are only two).
        let lefts = usable.map { $0.pose.leftward }
        let consensus: Vec3 = {
            if usable.count >= 3, let m = lefts.componentMedian(), m.length > 0.1 { return m.normalized }
            if let r = reference { return r.leftward }
            return lefts[0]
        }()
        var kept = usable.filter { simd_dot($0.pose.leftward, consensus) > 0 }
        let rejected = usable.filter { simd_dot($0.pose.leftward, consensus) <= 0 }.map(\.deviceID)
        if kept.isEmpty { kept = usable }

        // 2. Per-joint weights: tracked flag × how squarely the camera sees that side × distance.
        var weakJoints: [String: [TrackedJoint]] = [:]
        var weights = [[Float]](repeating: [], count: kept.count)
        for (k, o) in kept.enumerated() {
            let left = o.pose.leftward
            weights[k] = TrackedJoint.allCases.map { j in
                let p = o.pose[j]
                let toCam = (o.cameraPosition - p).normalized
                var w: Float = o.pose.isTracked(j) ? 1 : 0.15
                switch j.side {
                case .left: w *= 0.3 + 0.7 * max(0, (simd_dot(left, toCam) + 0.5) / 1.5)
                case .right: w *= 0.3 + 0.7 * max(0, (simd_dot(-left, toCam) + 0.5) / 1.5)
                case .center: break
                }
                let dist = simd_distance(o.cameraPosition, p)
                w /= max(1, dist / 3)
                w *= o.trust
                if w < 0.35 { weakJoints[o.deviceID, default: []].append(j) }
                return w
            }
        }

        // 3. Weighted average per joint, dropping estimates far from the weighted median.
        var fused = Pose.empty
        var agreement: [Float] = []
        for j in TrackedJoint.allCases {
            let ps = kept.map { $0.pose[j] }
            let ws = weights.map { $0[j.index] }
            guard ws.reduce(0, +) > 0 else { continue }
            let med = weightedMedian(ps, ws)
            var sum = Vec3.zero, wsum: Float = 0
            for (p, w) in zip(ps, ws) where simd_distance(p, med) < 0.25 {
                sum += w * p
                wsum += w
            }
            fused[j] = wsum > 0 ? sum / wsum : med
            fused.tracked[j.index] = kept.contains { $0.pose.isTracked(j) }
            let spread = zip(ps, ws).map { simd_distance($0.0, fused[j]) * $0.1 }.reduce(0, +) / max(ws.reduce(0, +), 1e-3)
            agreement.append(max(0, 1 - spread / 0.15))
        }
        let trackedShare = Float(fused.tracked.filter { $0 }.count) / Float(TrackedJoint.count)
        let conf = (agreement.isEmpty ? 0 : agreement.reduce(0, +) / Float(agreement.count)) * trackedShare
        return FusionResult(pose: fused, confidence: conf, rejected: rejected, weakJoints: weakJoints)
    }

    /// Per-axis weighted median.
    static func weightedMedian(_ ps: [Vec3], _ ws: [Float]) -> Vec3 {
        func axis(_ k: Int) -> Float {
            let pairs = zip(ps.map { $0[k] }, ws).sorted { $0.0 < $1.0 }
            let half = ws.reduce(0, +) / 2
            var acc: Float = 0
            for (v, w) in pairs {
                acc += w
                if acc >= half { return v }
            }
            return pairs.last?.0 ?? 0
        }
        return Vec3(axis(0), axis(1), axis(2))
    }
}
