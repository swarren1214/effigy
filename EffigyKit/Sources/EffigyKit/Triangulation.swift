import Foundation
import simd

/// One camera's sighting of a point: which camera, where (pixels), how much to trust it.
public struct Sighting: Sendable {
    public var camera: Int
    public var pixel: SIMD2<Float>
    public var weight: Float

    public init(camera: Int, pixel: SIMD2<Float>, weight: Float) {
        self.camera = camera; self.pixel = pixel; self.weight = weight
    }
}

public struct Triangulated: Sendable {
    public var point: Vec3
    /// Weighted mean reprojection error over the cameras kept (pixels).
    public var errorPX: Float
    /// Cameras that agreed (indices into the camera list).
    public var inliers: [Int]
}

/// Finds a 3D point from two or more cameras' 2D sightings.
public enum Triangulation {
    /// Sightings further than this from the agreed point are dropped as wrong.
    public static let inlierPX: Float = 14

    public static func triangulate(_ sightings: [Sighting], cameras: [CameraSnapshot]) -> Triangulated? {
        let usable = sightings.filter { $0.weight > 0.05 && $0.camera < cameras.count }
        guard usable.count >= 2 else { return nil }

        // Try every pair (cheap: at most a handful of cameras); keep the point most cameras agree on.
        var best: (Vec3, [Sighting])?
        if usable.count == 2 {
            if let p = solve(usable, cameras) { best = (p, usable) }
        } else {
            for i in 0..<usable.count {
                for j in (i + 1)..<usable.count {
                    guard let p = solve([usable[i], usable[j]], cameras) else { continue }
                    let agree = usable.filter { s in
                        guard cameras[s.camera].depth(of: p) > 0.05, let u = cameras[s.camera].project(p) else { return false }
                        return simd_distance(u, s.pixel) < inlierPX
                    }
                    if agree.count >= 2, agree.count > (best?.1.count ?? 0) ||
                        (agree.count == (best?.1.count ?? 0) && agree.map(\.weight).reduce(0, +) > (best?.1.map(\.weight).reduce(0, +) ?? 0)) {
                        best = (p, agree)
                    }
                }
            }
        }
        guard let found = best else { return nil }
        var point = found.0
        var kept = found.1
        // Refine on the agreeing cameras, weighting by 1/depth so the algebraic error tracks pixels.
        for _ in 0..<3 {
            guard let p = solve(kept, cameras, around: point) else { break }
            point = p
        }
        kept = kept.filter { cameras[$0.camera].depth(of: point) > 0.05 }
        guard kept.count >= 2 else { return nil }
        var errSum: Float = 0, wSum: Float = 0
        for s in kept {
            guard let u = cameras[s.camera].project(point) else { continue }
            errSum += simd_distance(u, s.pixel) * s.weight
            wSum += s.weight
        }
        return Triangulated(point: point, errorPX: wSum > 0 ? errSum / wSum : .infinity, inliers: kept.map(\.camera))
    }

    /// Weighted linear least squares: each sighting gives two equations on the 3D point.
    static func solve(_ sightings: [Sighting], _ cameras: [CameraSnapshot], around: Vec3? = nil) -> Vec3? {
        var ata = simd_float3x3(0)
        var atb = Vec3.zero
        for s in sightings {
            let cam = cameras[s.camera]
            let n = cam.lens.normalized(ofPixel: s.pixel)
            let m = cam.sharedToCamera
            // Rows of the 3×4 [R|t] (column-major storage → read across columns).
            let r0 = SIMD4(m.columns.0.x, m.columns.1.x, m.columns.2.x, m.columns.3.x)
            let r1 = SIMD4(m.columns.0.y, m.columns.1.y, m.columns.2.y, m.columns.3.y)
            let r2 = SIMD4(m.columns.0.z, m.columns.1.z, m.columns.2.z, m.columns.3.z)
            // x = Px / -Pz, y = -Py / -Pz  →  Px + x Pz = 0,  Py - y Pz = 0
            var w = s.weight
            if let a = around { w /= max(0.2, cam.depth(of: a)) }
            for row in [r0 + n.x * r2, r1 - n.y * r2] {
                let a = Vec3(row.x, row.y, row.z)
                let b = -row.w
                ata += w * simd_float3x3(a * a.x, a * a.y, a * a.z)
                atb += w * a * b
            }
        }
        guard abs(ata.determinant) > 1e-10 else { return nil }
        return ata.inverse * atb
    }
}
