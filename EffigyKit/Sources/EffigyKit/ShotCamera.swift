import Foundation
import simd

/// A recorded camera, ready to become a Cine Camera in Unreal: where it was and which way it
/// pointed for every frame of a processed take, in the same space as the solved body, plus the
/// lens. Sent beside the animation as `<Asset>.camera.json` (One-to-One Shot Plan, S1).
///
/// Directions are sent as forward and up vectors rather than rotations, so the importer only
/// has to map vectors into Unreal's axes (the same mapping it uses for the body) and never has
/// to convert a rotation between handednesses.
public struct ShotCamera: Codable, Sendable, Equatable {
    /// A point on the solved body at a few frames, in Effigy's space. The importer compares these
    /// with the same bones of the imported animation to confirm how Unreal mapped the axes.
    public struct Reference: Codable, Sendable, Equatable {
        /// Bone names from the root down to the bone measured.
        public var chain: [String]
        public var frames: [Int]
        /// One [x, y, z] (metres) per entry in `frames`.
        public var positions: [[Float]]
    }

    public var version = 1
    public var cameraName: String
    public var fps: Double
    /// The upright image (after turning the video by `videoRotation`).
    public var width: Int
    public var height: Int
    /// Degrees to turn the recorded video clockwise so it's upright.
    public var videoRotation: Double
    /// A nominal 36 mm-wide filmback and the focal length that gives the phone's exact field of
    /// view on it (so the number reads as a familiar full-frame focal length).
    public var sensorWidthMM: Float
    public var sensorHeightMM: Float
    public var focalLengthMM: Float
    /// Seconds into the video where frame 0 of the animation falls.
    public var videoOffsetSeconds: Double
    /// Per frame, Effigy space (Y up, metres): position, the direction the lens points, and the
    /// top of the upright image.
    public var positions: [[Float]]
    public var forwards: [[Float]]
    public var ups: [[Float]]
    public var reference: [Reference]

    public var frameCount: Int { positions.count }

    /// How far the camera travelled (metres).
    public var travel: Float {
        var d: Float = 0
        for k in 1..<max(1, positions.count) {
            d += simd_distance(Vec3(positions[k][0], positions[k][1], positions[k][2]),
                               Vec3(positions[k - 1][0], positions[k - 1][1], positions[k - 1][2]))
        }
        return d
    }

    /// Builds the camera for a processed take.
    /// - Parameters:
    ///   - path: the camera's ARKit-world transform over device time (from its `.joints` file).
    ///   - info: the recording's lens and orientation (`<Cam>.camera.json`).
    ///   - clock: device clock → Mac clock for this camera in this take.
    ///   - calibration: the camera's ARKit world → shared space.
    /// - Returns: nil when the camera has no usable path over the take.
    public static func build(name: String, path: CameraPath, info: CameraInfo, clock: ClockMapping,
                             calibration: DeviceCalibration, take: ProcessedTake) -> ShotCamera? {
        let n = take.frames.count
        guard n >= 2, path.times.count >= 2, info.width > 0, info.height > 0, info.fx > 0 else { return nil }
        let first = clock.deviceTime(forMac: take.startMacTime)
        let last = clock.deviceTime(forMac: take.startMacTime + Double(n - 1) / take.fps)
        // The recording must cover most of the take; a camera that joined late isn't a shot.
        let covered = min(last, path.times[path.times.count - 1]) - max(first, path.times[0])
        guard covered > 0.8 * (last - first) else { return nil }

        // Which camera axes are "up" and "right" in the upright image.
        let upAxis: Vec3, portrait: Bool
        switch info.orientation {
        case "portrait": upAxis = Vec3(-1, 0, 0); portrait = true
        case "portraitUpsideDown": upAxis = Vec3(1, 0, 0); portrait = true
        case "landscapeLeft": upAxis = Vec3(0, -1, 0); portrait = false
        default: upAxis = Vec3(0, 1, 0); portrait = false
        }
        let scale = calibration.focalScale ?? 1
        let w = portrait ? info.height : info.width
        let h = portrait ? info.width : info.height
        let focalPX = (portrait ? info.fy : info.fx) * scale
        let sensorW: Float = 36
        let floor = Vec3(0, take.floorShift, 0)

        var positions: [[Float]] = [], forwards: [[Float]] = [], ups: [[Float]] = []
        positions.reserveCapacity(n); forwards.reserveCapacity(n); ups.reserveCapacity(n)
        for k in 0..<n {
            let t = clock.deviceTime(forMac: take.startMacTime + Double(k) / take.fps)
            guard let world = path.interpolated(at: t) else { return nil }
            let m = calibration.worldToShared * world
            let p = m.translation + floor
            let f = m.transformDirection(Vec3(0, 0, -1)).normalized
            let u = m.transformDirection(upAxis).normalized
            positions.append([p.x, p.y, p.z])
            forwards.append([f.x, f.y, f.z])
            ups.append([u.x, u.y, u.z])
        }

        return ShotCamera(cameraName: name, fps: take.fps, width: w, height: h, videoRotation: info.displayRotation,
                          sensorWidthMM: sensorW, sensorHeightMM: sensorW * Float(h) / Float(w),
                          focalLengthMM: focalPX * sensorW / Float(w),
                          videoOffsetSeconds: first - info.videoStart,
                          positions: positions, forwards: forwards, ups: ups, reference: references(take))
    }

    /// Body points for the importer's axis check: bones spread up, sideways and forward.
    static func references(_ take: ProcessedTake) -> [Reference] {
        let bones = EffigySkeleton.bones
        let n = take.frames.count
        let frames = Array(Set([0, n / 3, 2 * n / 3, n - 1])).sorted()
        return ["pelvis", "thigh_l", "calf_l", "foot_l", "ball_l", "upperarm_l"].compactMap { name -> Reference? in
            guard let index = EffigySkeleton.index(of: name) else { return nil }
            var chain: [String] = []
            var i: Int? = index
            while let b = i { chain.insert(bones[b].name, at: 0); i = bones[b].parent }
            let pts: [[Float]] = frames.map { f in
                let p = take.frames[f].worldPositions[index]
                return [p.x, p.y, p.z]
            }
            return Reference(chain: chain, frames: frames, positions: pts)
        }
    }

    public func encoded() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return try enc.encode(self)
    }
}

extension CameraPath {
    /// The camera's transform at device time t, blended between the two recorded frames around
    /// it (position linearly, rotation along the shortest arc). Clamped at the ends.
    public func interpolated(at t: Double) -> simd_float4x4? {
        guard let firstTime = times.first, let lastTime = times.last else { return nil }
        if t <= firstTime || times.count == 1 { return transforms[0] }
        if t >= lastTime { return transforms[transforms.count - 1] }
        var lo = 0, hi = times.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if times[mid] <= t { lo = mid } else { hi = mid }
        }
        let span = times[hi] - times[lo]
        guard span > 1e-9 else { return transforms[lo] }
        let w = Float((t - times[lo]) / span)
        let a = transforms[lo], b = transforms[hi]
        func rotation(_ m: simd_float4x4) -> simd_quatf {
            simd_quatf(simd_float3x3(Vec3(m.columns.0.x, m.columns.0.y, m.columns.0.z).normalized,
                                     Vec3(m.columns.1.x, m.columns.1.y, m.columns.1.z).normalized,
                                     Vec3(m.columns.2.x, m.columns.2.y, m.columns.2.z).normalized))
        }
        let q = simd_slerp(rotation(a), rotation(b), w)
        return simd_float4x4(rotation: q, translation: simd_mix(a.translation, b.translation, Vec3(repeating: w)))
    }
}
