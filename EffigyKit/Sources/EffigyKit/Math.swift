import Foundation
import simd

// Small math helpers on top of simd. Conventions used across Effigy:
//   - Right-handed, Y up, metres. The character faces +Z in its rest pose; its left is +X.
//   - Rotations are simd_quatf. Matrices are column-major simd_float4x4 (as ARKit uses).

public typealias Vec3 = SIMD3<Float>

public extension SIMD3 where Scalar == Float {
    var length: Float { simd_length(self) }
    var normalized: Vec3 {
        let l = simd_length(self)
        return l > 1e-8 ? self / l : Vec3(0, 0, 0)
    }
    /// The part of `self` perpendicular to unit vector `axis`.
    func perpendicular(to axis: Vec3) -> Vec3 {
        let along: Float = simd_dot(self, axis)
        let projection: Vec3 = axis * along
        return self - projection
    }
}

public extension simd_float4x4 {
    var translation: Vec3 { Vec3(columns.3.x, columns.3.y, columns.3.z) }

    func transformPoint(_ p: Vec3) -> Vec3 {
        let r = self * SIMD4<Float>(p.x, p.y, p.z, 1)
        return Vec3(r.x, r.y, r.z)
    }

    func transformDirection(_ d: Vec3) -> Vec3 {
        let r = self * SIMD4<Float>(d.x, d.y, d.z, 0)
        return Vec3(r.x, r.y, r.z)
    }

    init(rotation q: simd_quatf, translation t: Vec3) {
        self.init(q)
        columns.3 = SIMD4<Float>(t.x, t.y, t.z, 1)
    }

    /// Rigid inverse (rotation + translation only), more stable than a general inverse.
    var rigidInverse: simd_float4x4 {
        let r = simd_float3x3(
            Vec3(columns.0.x, columns.0.y, columns.0.z),
            Vec3(columns.1.x, columns.1.y, columns.1.z),
            Vec3(columns.2.x, columns.2.y, columns.2.z)
        ).transpose
        let t = -(r * translation)
        var m = simd_float4x4(
            SIMD4<Float>(r.columns.0, 0),
            SIMD4<Float>(r.columns.1, 0),
            SIMD4<Float>(r.columns.2, 0),
            SIMD4<Float>(t, 1)
        )
        m.columns.3.w = 1
        return m
    }

    /// A rotation about Y by `yaw` radians followed by a translation.
    static func yawTranslation(yaw: Float, translation t: Vec3) -> simd_float4x4 {
        simd_float4x4(rotation: simd_quatf(angle: yaw, axis: Vec3(0, 1, 0)), translation: t)
    }
}

/// A rotation built from an orthonormal frame whose first axis is `primary` and second axis
/// is as close to `secondary` as possible. Columns are (primary, secondary', primary × secondary').
public func frameRotation(primary: Vec3, secondary: Vec3) -> simd_float3x3? {
    let p = primary.normalized
    guard p.length > 0.5 else { return nil }
    let s = secondary.perpendicular(to: p).normalized
    guard s.length > 0.5 else { return nil }
    let t = simd_cross(p, s)
    return simd_float3x3(p, s, t)
}

public enum EulerXYZ {
    /// Decomposes a rotation into FBX's default XYZ Euler order, in degrees.
    /// FBX applies X first, then Y, then Z: R = Rz * Ry * Rx (column vectors).
    public static func degrees(from q: simd_quatf) -> Vec3 {
        let m = simd_float3x3(q)
        // m = Rz * Ry * Rx. Element (row, col) = m[col][row].
        let r20 = m[0][2]
        let sinY: Float = Swift.max(-1, Swift.min(1, -r20))
        let y = asin(sinY)
        let x: Float
        let z: Float
        if abs(r20) < 0.9999 {
            x = atan2(m[1][2], m[2][2])
            z = atan2(m[0][1], m[0][0])
        } else {
            // Gimbal lock: fold Z into X.
            x = atan2(-m[2][1], m[1][1])
            z = 0
        }
        let toDegrees: Float = 180 / Float.pi
        return Vec3(x * toDegrees, y * toDegrees, z * toDegrees)
    }

    public static func quaternion(fromDegrees e: Vec3) -> simd_quatf {
        let toRadians: Float = Float.pi / 180
        let r = Vec3(e.x * toRadians, e.y * toRadians, e.z * toRadians)
        let qx = simd_quatf(angle: r.x, axis: Vec3(1, 0, 0))
        let qy = simd_quatf(angle: r.y, axis: Vec3(0, 1, 0))
        let qz = simd_quatf(angle: r.z, axis: Vec3(0, 0, 1))
        return qz * qy * qx
    }

    /// Makes a sequence of Euler triples continuous (no ±180° jumps between frames), which
    /// keeps FBX curves from spinning the long way round when Unreal interpolates them.
    public static func unwrap(_ eulers: [Vec3]) -> [Vec3] {
        guard var prev = eulers.first else { return [] }
        var out = [prev]
        for e in eulers.dropFirst() {
            var cur = e
            for i in 0..<3 {
                while cur[i] - prev[i] > 180 { cur[i] -= 360 }
                while cur[i] - prev[i] < -180 { cur[i] += 360 }
            }
            out.append(cur)
            prev = cur
        }
        return out
    }
}

public extension Array where Element == Float {
    func median() -> Float? {
        guard !isEmpty else { return nil }
        let s = sorted()
        let m = s.count / 2
        return s.count % 2 == 0 ? (s[m - 1] + s[m]) / 2 : s[m]
    }

    func percentile(_ p: Float) -> Float? {
        guard !isEmpty else { return nil }
        let s = sorted()
        let clamped: Float = Swift.max(0, Swift.min(1, p))
        let idx = Int((Float(s.count - 1) * clamped).rounded())
        return s[idx]
    }
}

public extension Array where Element == Vec3 {
    /// Per-axis median, robust to the odd wild sample.
    func componentMedian() -> Vec3? {
        guard !isEmpty else { return nil }
        let xs: [Float] = map { $0.x }
        let ys: [Float] = map { $0.y }
        let zs: [Float] = map { $0.z }
        return Vec3(xs.median()!, ys.median()!, zs.median()!)
    }
}
