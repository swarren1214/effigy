import Foundation
import simd

/// Phase D: uses the performer as the calibration object. Each camera's place in the room
/// (all six axes), focal length and radial distortion are tuned until the joints every camera
/// saw line up — and a camera with no calibration at all (a Mac webcam) can be placed from
/// scratch against joints the phones triangulated.
public enum BundleAdjust {
    public struct CameraResult: Sendable {
        public var deviceID: String
        /// Median reprojection error before and after (pixels).
        public var beforePX: Float
        public var afterPX: Float
        public var samples: Int
    }

    /// One sighting tied to the 3D point it should land on.
    struct Pair {
        var point: Vec3
        var pixel: SIMD2<Float>
        var weight: Float
        var devicePose: simd_float4x4
    }

    /// Correction parameters: rotation (axis-angle), translation, log focal scale, k1, k2.
    struct Params {
        var v = [Float](repeating: 0, count: 9)
    }

    // MARK: Refine every camera

    /// Alternates triangulating with the current cameras and refining each camera against those
    /// points. `fixed` keeps one camera's pose (the floor's reference) unchanged.
    public static func refine(_ tracks: [CameraTrack], start: Double, fps: Double, count: Int,
                              fixed: String?, rounds: Int = 3, every: Int = 3) -> (tracks: [CameraTrack], results: [CameraResult]) {
        var current = tracks
        var before: [String: Float] = [:]
        let frameCount = max(1, count / every)
        let step = Double(every) / fps
        for round in 0..<rounds {
            let frames = MultiView.triangulate(current, start: start, fps: 1 / step, count: frameCount)
            let pts = frames.map(\.points)
            for (k, tr) in current.enumerated() {
                let pairs = collect(tr, frames: frames, points: pts, start: start, step: step)
                guard pairs.count >= 30 else { continue }
                let e0 = medianError(tr, pairs, Params())
                if round == 0 { before[tr.deviceID] = e0 }
                let p = optimise(tr, pairs, start: Params(), poseFree: tr.deviceID != fixed, lensFree: true)
                current[k] = apply(p, to: tr)
            }
        }
        let frames = MultiView.triangulate(current, start: start, fps: 1 / step, count: frameCount)
        let pts = frames.map(\.points)
        let results = current.map { tr -> CameraResult in
            let pairs = collect(tr, frames: frames, points: pts, start: start, step: step)
            return CameraResult(deviceID: tr.deviceID, beforePX: before[tr.deviceID] ?? .nan,
                                afterPX: pairs.isEmpty ? .nan : medianError(tr, pairs, Params()), samples: pairs.count)
        }
        return (current, results)
    }

    /// Places an uncalibrated camera (a webcam) against points other cameras triangulated:
    /// tries starting positions around the performer and keeps the best fit.
    public static func place(_ track: CameraTrack, points: [[Vec3?]], start: Double, fps: Double) -> (CameraTrack, Float)? {
        // Pairs with the camera's own (identity) pose; the calibration's worldToShared is solved.
        var pairs: [Pair] = []
        var cursors = [Int](repeating: 0, count: BodyPoint.count)
        for (t, frame) in points.enumerated() where t % 2 == 0 {
            let dt = track.clock.deviceTime(forMac: start + Double(t) / fps)
            guard let pose = track.path.transform(at: dt) else { continue }
            for i in 0..<BodyPoint.count {
                guard let x = frame[i], let s = KeypointsFile.sample(track.keypoints, index: i, at: dt, cursor: &cursors[i]), s.z > 0.3 else { continue }
                pairs.append(Pair(point: x, pixel: SIMD2(s.x, s.y), weight: s.z, devicePose: pose))
            }
        }
        guard pairs.count >= 40 else { return nil }
        let centre = pairs.map(\.point).reduce(Vec3.zero, +) / Float(pairs.count)
        var best: (CameraTrack, Float)?
        for k in 0..<12 {
            let a = Float(k) / 12 * 2 * .pi
            let eye = centre + Vec3(3 * sin(a), 0.3, 3 * cos(a))
            var tr = track
            tr.calibration.worldToShared = lookAt(eye: eye, target: centre)
            let p = optimise(tr, pairs, start: Params(), poseFree: true, lensFree: false, iterations: 25)
            tr = apply(p, to: tr)
            let refined = apply(optimise(tr, pairs, start: Params(), poseFree: true, lensFree: true, iterations: 15), to: tr)
            let e = medianError(refined, pairs, Params())
            if e < (best?.1 ?? .infinity) { best = (refined, e) }
        }
        return best
    }

    /// Camera-to-shared transform for a camera at `eye` looking at `target` (+Y up, looks -Z).
    static func lookAt(eye: Vec3, target: Vec3) -> simd_float4x4 {
        let back = simd_normalize(eye - target)
        let right = simd_normalize(simd_cross(Vec3(0, 1, 0), back))
        let up = simd_cross(back, right)
        return simd_float4x4(SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), SIMD4(eye, 1))
    }

    // MARK: Internals

    static func collect(_ tr: CameraTrack, frames: [MultiViewFrame], points: [[Vec3?]], start: Double, step: Double) -> [Pair] {
        var pairs: [Pair] = []
        for (t, f) in frames.enumerated() {
            guard let c = f.cameras.firstIndex(where: { $0.id == tr.deviceID }),
                  let pose = tr.path.transform(at: tr.clock.deviceTime(forMac: start + Double(t) * step)) else { continue }
            for i in 0..<BodyPoint.count {
                guard let x = points[t][i], let s = f.sightings[i].first(where: { $0.camera == c }) else { continue }
                pairs.append(Pair(point: x, pixel: s.pixel, weight: s.weight, devicePose: pose))
            }
        }
        if pairs.count > 4000 {
            let k = pairs.count / 4000 + 1
            pairs = pairs.enumerated().filter { $0.offset % k == 0 }.map(\.element)
        }
        return pairs
    }

    static func apply(_ p: Params, to tr: CameraTrack) -> CameraTrack {
        var out = tr
        out.calibration.worldToShared = delta(p) * tr.calibration.worldToShared
        let scale = exp(p.v[6])
        out.lens.fx *= scale
        out.lens.fy *= scale
        out.lens.k1 += p.v[7]
        out.lens.k2 += p.v[8]
        out.calibration.focalScale = (tr.calibration.focalScale ?? 1) * scale
        out.calibration.k1 = out.lens.k1
        out.calibration.k2 = out.lens.k2
        return out
    }

    static func delta(_ p: Params) -> simd_float4x4 {
        let w = Vec3(p.v[0], p.v[1], p.v[2])
        let angle = simd_length(w)
        let q = angle > 1e-9 ? simd_quatf(angle: angle, axis: w / angle) : simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        return simd_float4x4(rotation: q, translation: Vec3(p.v[3], p.v[4], p.v[5]))
    }

    static func residuals(_ tr: CameraTrack, _ pairs: [Pair], _ p: Params) -> [Float] {
        let d = delta(p)
        var lens = tr.lens
        let scale = exp(p.v[6])
        lens.fx *= scale; lens.fy *= scale; lens.k1 += p.v[7]; lens.k2 += p.v[8]
        let w2s = d * tr.calibration.worldToShared
        var r: [Float] = []
        r.reserveCapacity(pairs.count * 2)
        for pr in pairs {
            let camToShared = w2s * pr.devicePose
            let pc = camToShared.rigidInverse.transformPoint(pr.point)
            guard let u = lens.project(pc) else { r += [50, 50]; continue }
            var e = u - pr.pixel
            let n = simd_length(e)
            if n > 8 { e *= sqrt(8 / n) }     // Huber-like: large errors pull less
            let s = sqrt(pr.weight)
            r += [e.x * s, e.y * s]
        }
        return r
    }

    static func medianError(_ tr: CameraTrack, _ pairs: [Pair], _ p: Params) -> Float {
        let d = delta(p)
        let w2s = d * tr.calibration.worldToShared
        let errs = pairs.compactMap { pr -> Float? in
            guard let u = tr.lens.project((w2s * pr.devicePose).rigidInverse.transformPoint(pr.point)) else { return nil }
            return simd_distance(u, pr.pixel)
        }
        return errs.median() ?? .infinity
    }

    /// Levenberg–Marquardt with a numeric Jacobian (9 parameters, a few thousand residuals).
    static func optimise(_ tr: CameraTrack, _ pairs: [Pair], start: Params, poseFree: Bool, lensFree: Bool,
                         iterations: Int = 20) -> Params {
        var p = start
        let free: [Int] = (poseFree ? Array(0..<6) : []) + (lensFree ? [6, 7] : [])
        guard !free.isEmpty else { return p }
        var lambda: Float = 1e-3
        var r = residuals(tr, pairs, p)
        var cost = r.reduce(0) { $0 + $1 * $1 }
        let eps: [Float] = [1e-4, 1e-4, 1e-4, 1e-4, 1e-4, 1e-4, 1e-4, 1e-4, 1e-4]
        for _ in 0..<iterations {
            // Numeric Jacobian columns for the free parameters.
            var cols: [[Float]] = []
            for k in free {
                var q = p
                q.v[k] += eps[k]
                let rq = residuals(tr, pairs, q)
                cols.append(zip(rq, r).map { ($0 - $1) / eps[k] })
            }
            let m = free.count
            var jtj = [[Float]](repeating: [Float](repeating: 0, count: m), count: m)
            var jtr = [Float](repeating: 0, count: m)
            for a in 0..<m {
                for b in a..<m {
                    var s: Float = 0
                    for i in r.indices { s += cols[a][i] * cols[b][i] }
                    jtj[a][b] = s; jtj[b][a] = s
                }
                var s: Float = 0
                for i in r.indices { s += cols[a][i] * r[i] }
                jtr[a] = s
            }
            var improved = false
            for _ in 0..<6 {
                var aug = jtj
                for a in 0..<m { aug[a][a] *= (1 + lambda); aug[a][a] += 1e-6 }
                guard let step = solveDense(aug, jtr.map { -$0 }) else { break }
                var q = p
                for (a, k) in free.enumerated() { q.v[k] += step[a] }
                let rq = residuals(tr, pairs, q)
                let c = rq.reduce(0) { $0 + $1 * $1 }
                if c < cost {
                    p = q; r = rq; cost = c
                    lambda = max(1e-7, lambda / 4)
                    improved = true
                    break
                }
                lambda *= 8
            }
            if !improved { break }
        }
        return p
    }

    /// Gaussian elimination with partial pivoting for a small dense system.
    static func solveDense(_ a: [[Float]], _ b: [Float]) -> [Float]? {
        let n = b.count
        var m = a.map { $0.map(Double.init) }
        var v = b.map(Double.init)
        for c in 0..<n {
            var piv = c
            for r in (c + 1)..<n where abs(m[r][c]) > abs(m[piv][c]) { piv = r }
            guard abs(m[piv][c]) > 1e-12 else { return nil }
            m.swapAt(c, piv); v.swapAt(c, piv)
            for r in (c + 1)..<n {
                let f = m[r][c] / m[c][c]
                guard f != 0 else { continue }
                for k in c..<n { m[r][k] -= f * m[c][k] }
                v[r] -= f * v[c]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            var s = v[r]
            for k in (r + 1)..<n { s -= m[r][k] * x[k] }
            x[r] = s / m[r][r]
        }
        return x.map(Float.init)
    }
}
