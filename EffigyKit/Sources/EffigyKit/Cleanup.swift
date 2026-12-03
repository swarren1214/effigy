import Foundation
import simd

/// The cleanup settings shown in the take inspector. Stored in take.json.
public struct CleanupSettings: Codable, Sendable, Equatable {
    public var smoothing = true
    public var smoothingStrength: Float = 0.55
    public var fixedBoneLengths = true      // always on in the solver; the toggle only affects preview
    public var footLocking = true
    public var footLockStrength: Float = 0.7
    public var floorSnap = true
    public var rootMotion = false
    public var trimStart: Double = 0         // seconds
    public var trimEnd: Double? = nil        // seconds; nil = end of take

    public init() {}
}

/// Planted-foot intervals for one foot, in frame indices (inclusive).
public struct FootContacts: Codable, Sendable, Equatable {
    public var left: [ClosedRange<Int>]
    public var right: [ClosedRange<Int>]
}

public struct QualityReport: Codable, Sendable, Equatable {
    /// Standard deviation of raw bone lengths before the solver fixed them (cm).
    public var boneStretchCM: Float
    /// Mean foot speed while planted after cleanup (cm/s).
    public var footSlideCMPerSecond: Float
    /// Device-frames thrown out for facing the wrong way or swapping sides.
    public var swapsDropped: Int
}

public enum Cleanup {

    /// How far up (metres) `floorSnap` moves a take. Anything else placed in the take's space,
    /// such as a recorded camera, has to move by the same amount.
    public static func floorOffset(_ poses: [Pose]) -> Float {
        let samples = poses.flatMap { p -> [Float] in
            [p[.leftToes].y, p[.rightToes].y, p[.leftFoot].y - 0.08, p[.rightFoot].y - 0.08]
        }
        return samples.percentile(0.05).map { -$0 } ?? 0
    }

    /// Moves the whole take so the planted feet sit at height 0.
    public static func floorSnap(_ poses: [Pose]) -> [Pose] {
        let shift = Vec3(0, floorOffset(poses), 0)
        guard shift.y != 0 else { return poses }
        return poses.map { p in
            var q = p
            q.positions = p.positions.map { $0 + shift }
            return q
        }
    }

    /// Finds planted intervals: the foot is near the floor and barely moving for at least 4 frames.
    public static func detectContacts(_ poses: [Pose], fps: Double) -> FootContacts {
        func detect(ankle: TrackedJoint, toe: TrackedJoint) -> [ClosedRange<Int>] {
            var flags = [Bool](repeating: false, count: poses.count)
            for i in poses.indices {
                let a = poses[max(0, i - 1)], b = poses[min(poses.count - 1, i + 1)]
                let speed = (b[ankle] - a[ankle]).length * Float(fps) / 2
                let low = poses[i][toe].y < 0.06 || poses[i][ankle].y < 0.14
                flags[i] = low && speed < 0.3
            }
            var out: [ClosedRange<Int>] = []
            var start: Int?
            for i in 0...flags.count {
                let on = i < flags.count && flags[i]
                if on, start == nil { start = i }
                if !on, let s = start {
                    if i - s >= 4 { out.append(s...(i - 1)) }
                    start = nil
                }
            }
            return out
        }
        return FootContacts(left: detect(ankle: .leftFoot, toe: .leftToes),
                            right: detect(ankle: .rightFoot, toe: .rightToes))
    }

    /// Pins each planted foot in place (blended by `strength`) and re-solves the knee with
    /// two-bone IK so thigh and shin keep their lengths.
    public static func lockFeet(_ poses: [Pose], contacts: FootContacts, strength: Float) -> [Pose] {
        var out = poses
        func apply(_ ranges: [ClosedRange<Int>], hip: TrackedJoint, knee: TrackedJoint, ankle: TrackedJoint,
                   toe: TrackedJoint, toeEnd: TrackedJoint) {
            for r in ranges {
                let anchor = r.map { poses[$0][ankle] }.componentMedian()!
                let anchorFloor = Vec3(anchor.x, max(anchor.y, 0.06), anchor.z)
                for i in r {
                    // Ease in and out over 3 frames at each end of the contact.
                    let edge = Float(min(i - r.lowerBound, r.upperBound - i))
                    let w = strength * min(1, (edge + 1) / 3)
                    let target = simd_mix(poses[i][ankle], anchorFloor, Vec3(repeating: w))
                    let delta = target - poses[i][ankle]
                    var p = out[i]
                    let thigh = simd_distance(poses[i][hip], poses[i][knee])
                    let shin = simd_distance(poses[i][knee], poses[i][ankle])
                    p[knee] = twoBoneKnee(hip: p[hip], knee: p[knee], ankle: target, upper: thigh, lower: shin)
                    p[ankle] = target
                    p[toe] = p[toe] + delta
                    p[toeEnd] = p[toeEnd] + delta
                    out[i] = p
                }
            }
        }
        apply(contacts.left, hip: .leftUpLeg, knee: .leftLeg, ankle: .leftFoot, toe: .leftToes, toeEnd: .leftToesEnd)
        apply(contacts.right, hip: .rightUpLeg, knee: .rightLeg, ankle: .rightFoot, toe: .rightToes, toeEnd: .rightToesEnd)
        return out
    }

    /// Knee position for a two-bone chain reaching `ankle`, keeping the knee on the same side
    /// of the hip–ankle line as before.
    public static func twoBoneKnee(hip: Vec3, knee: Vec3, ankle: Vec3, upper: Float, lower: Float) -> Vec3 {
        var toAnkle = ankle - hip
        var d = toAnkle.length
        guard d > 1e-4 else { return knee }
        let maxReach = (upper + lower) * 0.999
        if d > maxReach { toAnkle = toAnkle / d * maxReach; d = maxReach }
        let axis = toAnkle / d
        // Distance along the axis to the knee's foot point, and the knee's height off the axis.
        let a = (upper * upper - lower * lower + d * d) / (2 * d)
        let h = sqrt(max(0, upper * upper - a * a))
        var bend = (knee - hip).perpendicular(to: axis)
        if bend.length < 1e-4 { bend = Vec3(0, 0, 1).perpendicular(to: axis) }
        return hip + axis * a + bend.normalized * h
    }

    /// Mean speed of planted feet after cleanup, in cm/s.
    public static func footSlide(_ frames: [SolvedFrame], contacts: FootContacts, fps: Double) -> Float {
        guard let footL = EffigySkeleton.index(of: "foot_l"), let footR = EffigySkeleton.index(of: "foot_r") else { return 0 }
        var speeds: [Float] = []
        func measure(_ ranges: [ClosedRange<Int>], _ bone: Int) {
            for r in ranges {
                for i in r where i + 1 <= r.upperBound && i + 1 < frames.count {
                    speeds.append(simd_distance(frames[i].worldPositions[bone], frames[i + 1].worldPositions[bone]) * Float(fps))
                }
            }
        }
        measure(contacts.left, footL)
        measure(contacts.right, footR)
        return speeds.isEmpty ? 0 : speeds.reduce(0, +) / Float(speeds.count) * 100
    }

    /// Spread of raw bone lengths (cm): how much the source data stretched before solving.
    public static func boneStretch(_ poses: [Pose]) -> Float {
        var devs: [Float] = []
        for b in EffigySkeleton.bones {
            guard let h = b.head, let t = b.tail else { continue }
            let ls = poses.filter { $0.isTracked(h) && $0.isTracked(t) }.map { simd_distance($0[h], $0[t]) }
            guard ls.count > 2 else { continue }
            let mean = ls.reduce(0, +) / Float(ls.count)
            let v = ls.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(ls.count)
            devs.append(sqrt(v))
        }
        return devs.isEmpty ? 0 : devs.reduce(0, +) / Float(devs.count) * 100
    }
}
