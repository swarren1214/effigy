import Foundation
import simd

/// One camera's recording, ready for multi-view solving.
public struct CameraTrack: Sendable {
    public var deviceID: String
    public var lens: CameraLens
    public var clock: ClockMapping
    /// Where the camera was in its own world over time (ARKit camera transforms; a fixed
    /// identity for a Mac webcam, whose calibration holds its place in the room).
    public var path: CameraPath
    public var calibration: DeviceCalibration
    public var keypoints: [KeypointFrame]
    /// How much this camera's sightings count (webcams start lower).
    public var trust: Float

    public init(deviceID: String, lens: CameraLens, clock: ClockMapping, path: CameraPath,
                calibration: DeviceCalibration, keypoints: [KeypointFrame], trust: Float = 1) {
        self.deviceID = deviceID; self.lens = lens; self.clock = clock; self.path = path
        self.calibration = calibration; self.keypoints = keypoints; self.trust = trust
    }

    /// This camera at a Mac-clock time.
    public func snapshot(atMac t: Double) -> CameraSnapshot? {
        guard let pose = path.transform(at: clock.deviceTime(forMac: t)) else { return nil }
        return CameraSnapshot(id: deviceID, lens: lens, cameraToShared: calibration.worldToShared * pose)
    }
}

/// Every camera's sightings and the triangulated points for one output frame.
public struct MultiViewFrame: Sendable {
    public var cameras: [CameraSnapshot]
    /// Per point (KeypointFrame.all order): the sightings, and the triangulated point if any.
    public var sightings: [[Sighting]]
    public var points: [Vec3?]
}

public enum MultiView {
    /// Samples every camera at each output frame time (Mac clock) and triangulates every point.
    public static func triangulate(_ tracks: [CameraTrack], start: Double, fps: Double, count: Int) -> [MultiViewFrame] {
        let n = KeypointFrame.pointCount
        var cursors = Array(repeating: Array(repeating: 0, count: n), count: tracks.count)
        var out: [MultiViewFrame] = []
        out.reserveCapacity(count)
        for f in 0..<count {
            let t = start + Double(f) / fps
            var cams: [CameraSnapshot] = []
            var trackIndex: [Int] = []
            for (k, tr) in tracks.enumerated() {
                if let s = tr.snapshot(atMac: t) { cams.append(s); trackIndex.append(k) }
            }
            var sightings = Array(repeating: [Sighting](), count: n)
            for (c, k) in trackIndex.enumerated() {
                let tr = tracks[k]
                let dt = tr.clock.deviceTime(forMac: t)
                for i in 0..<n {
                    guard let p = KeypointsFile.sample(tr.keypoints, index: i, at: dt, cursor: &cursors[k][i]), p.z > 0.1 else { continue }
                    sightings[i].append(Sighting(camera: c, pixel: SIMD2(p.x, p.y), weight: p.z * tr.trust))
                }
            }
            let points = sightings.map { Triangulation.triangulate($0, cameras: cams)?.point }
            out.append(MultiViewFrame(cameras: cams, sightings: sightings, points: points))
        }
        return out
    }
}

/// Phase C: refines every triangulated point over the whole take at once — robust reprojection
/// in every camera, smooth motion, and fixed bone lengths — by Gauss-Newton sweeps.
public enum TakeSolver {
    public struct Settings: Sendable {
        public var iterations = 8
        /// Pixel noise expected in a 2D detection.
        public var pixelSigma: Float = 3
        /// Allowed second difference between frames (metres).
        public var smoothSigma: Float = 0.012
        /// Allowed bone-length deviation (metres).
        public var boneSigma: Float = 0.01
        /// Beyond this many pixels a sighting's pull is capped (Huber).
        public var huberPX: Float = 6
        public init() {}
    }

    public struct Result: Sendable {
        public var points: [[Vec3?]]
        /// Median reprojection error per camera (pixels), over every sighting it contributed.
        public var cameraErrorPX: [String: Float]
        /// Median reprojection error per body point.
        public var pointErrorPX: [Int: Float]
        public var medianErrorPX: Float
    }

    public static func solve(_ frames: [MultiViewFrame], settings: Settings = Settings()) -> Result {
        let n = KeypointFrame.pointCount
        var pts = frames.map(\.points)
        fillGaps(&pts, maxGap: 12)

        // Bone lengths: median of the triangulated distances over the take.
        var lengths: [Int: Float] = [:]
        for (k, (a, b)) in BodyPoint.bones.enumerated() {
            let ds = pts.compactMap { f -> Float? in
                guard let pa = f[a.rawValue], let pb = f[b.rawValue] else { return nil }
                return simd_distance(pa, pb)
            }
            if let m = ds.median() { lengths[k] = m }
        }
        var neighbours = Array(repeating: [(Int, Int)](), count: n)   // point → (other point, bone index)
        for (k, (a, b)) in BodyPoint.bones.enumerated() where lengths[k] != nil {
            neighbours[a.rawValue].append((b.rawValue, k))
            neighbours[b.rawValue].append((a.rawValue, k))
        }

        let ip = 1 / (settings.pixelSigma * settings.pixelSigma)
        let isq = 1 / (settings.smoothSigma * settings.smoothSigma)
        let ib = 1 / (settings.boneSigma * settings.boneSigma)
        for _ in 0..<settings.iterations {
            for t in frames.indices {
                let cams = frames[t].cameras
                for i in 0..<n {
                    guard var x = pts[t][i] else { continue }
                    var h = simd_float3x3(0)
                    var g = Vec3.zero
                    // Reprojection in each camera that saw it.
                    for s in frames[t].sightings[i] {
                        let cam = cams[s.camera]
                        let m = cam.sharedToCamera
                        let p = m.transformPoint(x)
                        guard p.z < -0.05, let u = cam.lens.project(p) else { continue }
                        let r = u - s.pixel
                        let rn = simd_length(r)
                        let robust: Float = rn > settings.huberPX ? settings.huberPX / rn : 1
                        let w = s.weight * robust * ip
                        let iz = 1 / p.z
                        let dx = Vec3(-iz, 0, p.x * iz * iz) * cam.lens.fx
                        let dy = Vec3(0, iz, -p.y * iz * iz) * cam.lens.fy
                        let rot = simd_float3x3(Vec3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                                                Vec3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                                                Vec3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
                        let jx = rot.transpose * dx, jy = rot.transpose * dy
                        h += w * (outer(jx) + outer(jy))
                        g += w * (jx * r.x + jy * r.y)
                    }
                    // Smooth motion: stay near the midpoint of the neighbouring frames.
                    if t > 0, t + 1 < pts.count, let a = pts[t - 1][i], let b = pts[t + 1][i] {
                        let r = x - (a + b) / 2
                        h += isq * matrix_identity_float3x3
                        g += isq * r
                    }
                    // Fixed bone lengths.
                    for (o, k) in neighbours[i] {
                        guard let y = pts[t][o], let len = lengths[k] else { continue }
                        let d = x - y
                        let dist = simd_length(d)
                        guard dist > 1e-4 else { continue }
                        let jdir = d / dist
                        h += ib * outer(jdir)
                        g += ib * jdir * (dist - len)
                    }
                    guard abs(h.determinant) > 1e-12 else { continue }
                    let step = h.inverse * g
                    guard simd_length(step) < 0.5 else { continue }
                    x -= step
                    pts[t][i] = x
                }
            }
        }

        // Report reprojection error.
        var perCamera: [String: [Float]] = [:], perPoint: [Int: [Float]] = [:], all: [Float] = []
        for (t, f) in frames.enumerated() {
            for i in 0..<n {
                guard let x = pts[t][i] else { continue }
                for s in f.sightings[i] {
                    guard let u = f.cameras[s.camera].project(x) else { continue }
                    let e = simd_distance(u, s.pixel)
                    perCamera[f.cameras[s.camera].id, default: []].append(e)
                    if i < BodyPoint.count { perPoint[i, default: []].append(e) }
                    all.append(e)
                }
            }
        }
        return Result(points: pts, cameraErrorPX: perCamera.compactMapValues { $0.median() },
                      pointErrorPX: perPoint.compactMapValues { $0.median() }, medianErrorPX: all.median() ?? 0)
    }

    @inline(__always) static func outer(_ a: Vec3) -> simd_float3x3 { simd_float3x3(a * a.x, a * a.y, a * a.z) }

    /// Linearly fills gaps of up to `maxGap` frames in each point's track.
    static func fillGaps(_ pts: inout [[Vec3?]], maxGap: Int) {
        guard let width = pts.first?.count else { return }
        for i in 0..<width {
            var last: Int?
            for t in pts.indices {
                guard let p = pts[t][i] else { continue }
                if let l = last, t - l > 1, t - l <= maxGap + 1, let a = pts[l][i] {
                    for k in (l + 1)..<t {
                        let w = Float(k - l) / Float(t - l)
                        pts[k][i] = a + (p - a) * w
                    }
                }
                last = t
            }
        }
    }

    /// Places the triangulated body points onto ARKit-fused poses: the fused pose is moved
    /// rigidly onto the measured points (so the joints only ARKit has — spine, toes — come
    /// along), then every measured joint takes its measured position.
    public static func merge(_ points: [[Vec3?]], into poses: [Pose]) -> (poses: [Pose], measured: Int) {
        var out = poses
        var measured = 0
        for t in out.indices where t < points.count {
            var from: [Vec3] = [], to: [Vec3] = []
            for bp in BodyPoint.allCases {
                guard let j = bp.joint, let p = points[t][bp.rawValue], out[t].isTracked(j) || out[t][j] != .zero else { continue }
                from.append(out[t][j])
                to.append(p)
            }
            guard from.count >= 4, let fit = RigidFit.fit(from: from, to: to) else { continue }
            var pose = out[t]
            for j in TrackedJoint.allCases { pose[j] = fit.apply(pose[j]) }
            for bp in BodyPoint.allCases {
                guard let j = bp.joint, let p = points[t][bp.rawValue] else { continue }
                pose[j] = p
                pose.tracked[j.index] = true
            }
            if let l = points[t][BodyPoint.leftEar.rawValue], let r = points[t][BodyPoint.rightEar.rawValue] {
                pose[.head] = (l + r) / 2
                pose.tracked[TrackedJoint.head.index] = true
            }
            out[t] = pose
            measured += 1
        }
        return (out, measured)
    }
}
