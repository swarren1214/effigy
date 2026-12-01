import Foundation
import simd

/// Phase F: finger joint angles from triangulated hand points — a bend for every segment and
/// a spread for each finger — instead of one curl per finger.
public enum HandSolver {
    public struct Result: Sendable, Equatable {
        /// 15 bends (radians): digit × 3 + segment, thumb first. NaN = not seen.
        public var bends: [Float]
        /// 5 spreads (radians) about the palm's normal, relative to the middle finger.
        public var spreads: [Float]
    }

    /// - Parameter points: the hand's 21 points (HandPoint order) in 3D; nil = not seen.
    public static func solve(_ points: [Vec3?]) -> Result? {
        guard points.count == HandPoint.count, let wrist = points[HandPoint.wrist.rawValue],
              let index = points[HandPoint.indexMCP.rawValue], let little = points[HandPoint.littleMCP.rawValue],
              let middle = points[HandPoint.middleMCP.rawValue] else { return nil }
        let palmNormal = simd_cross(index - wrist, little - wrist)
        guard simd_length(palmNormal) > 1e-6 else { return nil }
        let n = simd_normalize(palmNormal)

        var bends = [Float](repeating: .nan, count: 15)
        var spreads = [Float](repeating: 0, count: 5)
        var middleDir: Vec3?
        if let pip = points[HandPoint.middlePIP.rawValue] { middleDir = flatten(pip - middle, n) }

        for (d, chain) in HandPoint.fingers.enumerated() {
            let p = chain.map { points[$0.rawValue] }
            // Segment 0 bends at the base, relative to the line from the wrist.
            if let a = p[0], let b = p[1] {
                var angle = angleBetween(a - wrist, b - a)
                if d == 0 { angle = max(0, angle - 0.6) }       // the thumb's resting angle
                bends[d * 3] = min(angle, FingerRef.maxBend[d][0] * 1.2)
                if d != 2, let md = middleDir {
                    let dir = flatten(b - a, n)
                    if simd_length(dir) > 1e-6, simd_length(md) > 1e-6 {
                        spreads[d] = signedAngle(from: md, to: dir, about: n)
                    }
                }
            }
            for s in 1..<3 {
                guard let a = p[s - 1], let b = p[s], let c = p[s + 1] else { continue }
                bends[d * 3 + s] = min(angleBetween(b - a, c - b), FingerRef.maxBend[d][s] * 1.2)
            }
        }
        return Result(bends: bends, spreads: spreads)
    }

    static func flatten(_ v: Vec3, _ n: Vec3) -> Vec3 { v - simd_dot(v, n) * n }

    static func angleBetween(_ a: Vec3, _ b: Vec3) -> Float {
        let la = simd_length(a), lb = simd_length(b)
        guard la > 1e-6, lb > 1e-6 else { return 0 }
        return acos(min(1, max(-1, simd_dot(a, b) / (la * lb))))
    }

    static func signedAngle(from a: Vec3, to b: Vec3, about n: Vec3) -> Float {
        let an = simd_normalize(a), bn = simd_normalize(b)
        return atan2(simd_dot(simd_cross(an, bn), n), simd_dot(an, bn))
    }
}
