import Foundation
import simd

/// Best rigid transform (rotation + translation) taking one point set onto another, by Horn's
/// quaternion method. Used to bring Vision's body pose into ARKit's space each frame.
public enum RigidFit {
    public struct Result: Sendable {
        public var rotation: simd_quatf
        public var translation: Vec3
        public var rmsMetres: Float
        public func apply(_ p: Vec3) -> Vec3 { rotation.act(p) + translation }
    }

    public static func fit(from a: [Vec3], to b: [Vec3]) -> Result? {
        let n = min(a.count, b.count)
        guard n >= 3 else { return nil }
        let ca = a.prefix(n).reduce(Vec3.zero, +) / Float(n)
        let cb = b.prefix(n).reduce(Vec3.zero, +) / Float(n)
        // Cross-covariance S = Σ (a - ca)(b - cb)ᵀ
        var s = simd_float3x3()
        for k in 0..<n {
            let p = a[k] - ca, q = b[k] - cb
            s.columns.0 += p * q.x
            s.columns.1 += p * q.y
            s.columns.2 += p * q.z
        }
        // s[col][row]: element (row i, col j) = Σ p_i q_j
        func e(_ i: Int, _ j: Int) -> Float { s[j][i] }
        let sxx = e(0, 0), sxy = e(0, 1), sxz = e(0, 2)
        let syx = e(1, 0), syy = e(1, 1), syz = e(1, 2)
        let szx = e(2, 0), szy = e(2, 1), szz = e(2, 2)
        let nmat: [[Float]] = [
            [sxx + syy + szz, syz - szy, szx - sxz, sxy - syx],
            [syz - szy, sxx - syy - szz, sxy + syx, szx + sxz],
            [szx - sxz, sxy + syx, -sxx + syy - szz, syz + szy],
            [sxy - syx, szx + sxz, syz + szy, -sxx - syy + szz]
        ]
        guard let v = largestEigenvector(nmat) else { return nil }
        let q = simd_quatf(ix: v[1], iy: v[2], iz: v[3], r: v[0]).normalized
        let t = cb - q.act(ca)
        var err: Float = 0
        for k in 0..<n { err += simd_length_squared(q.act(a[k]) + t - b[k]) }
        return Result(rotation: q, translation: t, rmsMetres: sqrt(err / Float(n)))
    }

    /// Jacobi eigenvalue iteration for a symmetric 4×4 matrix; returns the eigenvector of the
    /// largest eigenvalue.
    static func largestEigenvector(_ m0: [[Float]]) -> [Float]? {
        var a = m0.map { $0.map(Double.init) }
        var v: [[Double]] = (0..<4).map { i in (0..<4).map { $0 == i ? 1 : 0 } }
        for _ in 0..<60 {
            var off = 0.0
            for i in 0..<4 { for j in (i + 1)..<4 { off += a[i][j] * a[i][j] } }
            if off < 1e-18 { break }
            for p in 0..<3 {
                for q in (p + 1)..<4 where abs(a[p][q]) > 1e-15 {
                    let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
                    let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + sqrt(theta * theta + 1))
                    let c = 1 / sqrt(t * t + 1), s = t * c
                    for k in 0..<4 {
                        let akp = a[k][p], akq = a[k][q]
                        a[k][p] = c * akp - s * akq
                        a[k][q] = s * akp + c * akq
                    }
                    for k in 0..<4 {
                        let apk = a[p][k], aqk = a[q][k]
                        a[p][k] = c * apk - s * aqk
                        a[q][k] = s * apk + c * aqk
                    }
                    for k in 0..<4 {
                        let vkp = v[k][p], vkq = v[k][q]
                        v[k][p] = c * vkp - s * vkq
                        v[k][q] = s * vkp + c * vkq
                    }
                }
            }
        }
        let best = (0..<4).max { a[$0][$0] < a[$1][$1] }!
        let vec = (0..<4).map { Float(v[$0][best]) }
        return vec.allSatisfy(\.isFinite) ? vec : nil
    }
}

/// Fills joints ARKit lost using a second estimate of the same frame (e.g. Vision's 3D body
/// pose), after fitting it rigidly onto the joints both sources agree on.
public enum SecondOpinion {
    /// - Parameters:
    ///   - arkit: the device's pose (its world space).
    ///   - other: the second estimate for some joints, in any frame of reference.
    /// - Returns: the merged pose and how many joints were filled; nil if the two disagree
    ///   (rms over 8 cm), which usually means the second estimate swapped sides.
    public static func merge(arkit: Pose, other: [TrackedJoint: Vec3]) -> (Pose, Int)? {
        let anchors = other.keys.filter { arkit.isTracked($0) }.sorted { $0.index < $1.index }
        guard anchors.count >= 4 else { return nil }
        guard let fit = RigidFit.fit(from: anchors.map { other[$0]! }, to: anchors.map { arkit[$0] }),
              fit.rmsMetres < 0.08 else { return nil }
        var out = arkit
        var filled = 0
        for (j, p) in other where !arkit.isTracked(j) {
            out[j] = fit.apply(p)
            out.tracked[j.index] = true
            filled += 1
        }
        return (out, filled)
    }
}
