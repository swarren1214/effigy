import Foundation
import simd

/// How far each bone may bend (swing) and twist relative to its parent, so the solver never
/// produces a pose a body can't make. Knees and elbows already bend in one plane by
/// construction (see SkeletonSolver); these limits catch the rest: wild twists, spines folding
/// in half, feet turned backwards.
public enum JointLimits {
    public struct Limit: Sendable {
        public var swing: Float   // radians
        public var twist: Float   // radians
    }

    static func deg(_ s: Float, _ t: Float) -> Limit { Limit(swing: s * .pi / 180, twist: t * .pi / 180) }

    public static let table: [String: Limit] = [
        "spine_01": deg(30, 25), "spine_02": deg(30, 25), "spine_03": deg(30, 25), "spine_04": deg(30, 25), "spine_05": deg(30, 25),
        "neck_01": deg(40, 40), "neck_02": deg(40, 40), "head": deg(60, 70),
        "clavicle_l": deg(35, 20), "clavicle_r": deg(35, 20),
        "upperarm_l": deg(180, 100), "upperarm_r": deg(180, 100),
        "lowerarm_l": deg(160, 90), "lowerarm_r": deg(160, 90),
        "hand_l": deg(90, 60), "hand_r": deg(90, 60),
        "thigh_l": deg(140, 60), "thigh_r": deg(140, 60),
        "calf_l": deg(160, 25), "calf_r": deg(160, 25),
        "foot_l": deg(70, 35), "foot_r": deg(70, 35),
        "ball_l": deg(60, 10), "ball_r": deg(60, 10)
    ]

    /// Per-bone limits in skeleton order (nil = unlimited).
    public static let byIndex: [Limit?] = EffigySkeleton.bones.map { table[$0.name] }

    /// Splits a local rotation into a twist about the bone's own rest direction and the swing
    /// that's left, clamps each, and puts them back together.
    public static func clamp(_ q: simd_quatf, boneIndex i: Int) -> simd_quatf {
        guard i < byIndex.count, let limit = byIndex[i] else { return q }
        let axis = EffigySkeleton.bones[i].restDirection
        var (swing, twist) = swingTwist(q, axis: axis)
        twist = clampAngle(twist, limit.twist)
        swing = clampAngle(swing, limit.swing)
        return (swing * twist).normalized
    }

    /// q = swing * twist, with twist about `axis`.
    public static func swingTwist(_ q: simd_quatf, axis: Vec3) -> (simd_quatf, simd_quatf) {
        let p = simd_dot(q.imag, axis) * axis
        var twist = simd_quatf(ix: p.x, iy: p.y, iz: p.z, r: q.real)
        if simd_length(twist.vector) < 1e-6 {
            twist = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        } else {
            twist = twist.normalized
        }
        let swing = q * twist.inverse
        return (swing, twist)
    }

    static func clampAngle(_ q: simd_quatf, _ maxAngle: Float) -> simd_quatf {
        var q = q
        if q.real < 0 { q = simd_quatf(vector: -q.vector) }
        let angle = 2 * acos(min(1, max(-1, q.real)))
        guard angle > maxAngle, simd_length(q.imag) > 1e-6 else { return q }
        return simd_quatf(angle: maxAngle, axis: simd_normalize(q.imag))
    }
}
