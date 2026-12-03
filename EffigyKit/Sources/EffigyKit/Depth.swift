import Foundation
import simd

/// One reading from a phone's depth sensor (the selfie camera's TrueDepth): distance along the
/// camera's view axis for a grid of pixels, in millimetres; 0 = the sensor had no reading there.
public struct DepthFrame: Sendable, Equatable {
    public var deviceTime: Double
    public var width: Int
    public var height: Int
    public var millimetres: [UInt16]

    public init(deviceTime: Double, width: Int, height: Int, millimetres: [UInt16]) {
        self.deviceTime = deviceTime; self.width = width; self.height = height; self.millimetres = millimetres
    }

    /// Metres at a pixel of the depth grid; nil outside it or where there was no reading.
    public func metres(x: Int, y: Int) -> Float? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let v = millimetres[y * width + x]
        return v == 0 ? nil : Float(v) / 1000
    }
}

/// `<Cam>.depth`: the depth sensor's readings during a take, in the video's own (sensor)
/// orientation. Layout: "EFD1", UInt16 width, UInt16 height, Float32 fx, fy, cx, cy (the lens
/// for this grid, in grid pixels), then records: Float64 device time, UInt32 length, and that
/// many bytes of zlib-compressed little-endian UInt16 millimetres.
public enum DepthFile {
    static let magic = Data("EFD1".utf8)

    public enum ReadError: Error { case notADepthFile }

    public static func header(lens: CameraLens) -> Data {
        var w = BinaryWriter()
        w.bytes(magic)
        w.u16(UInt16(clamping: lens.width)); w.u16(UInt16(clamping: lens.height))
        w.f32(lens.fx); w.f32(lens.fy); w.f32(lens.cx); w.f32(lens.cy)
        return w.data
    }

    public static func record(time: Double, millimetres: [UInt16]) -> Data? {
        let raw = millimetres.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let packed = try? (raw as NSData).compressed(using: .zlib) as Data else { return nil }
        var w = BinaryWriter()
        w.f64(time)
        w.u32(UInt32(packed.count))
        w.bytes(packed)
        return w.data
    }

    public static func read(_ url: URL) throws -> (lens: CameraLens, frames: [DepthFrame]) {
        var r = BinaryReader(try Data(contentsOf: url))
        guard try r.bytes(4) == magic else { throw ReadError.notADepthFile }
        let width = Int(try r.u16()), height = Int(try r.u16())
        let lens = CameraLens(fx: try r.f32(), fy: try r.f32(), cx: try r.f32(), cy: try r.f32(), width: width, height: height)
        var frames: [DepthFrame] = []
        while r.remaining >= 12 {
            let t = try r.f64()
            let n = Int(try r.u32())
            guard r.remaining >= n else { break }   // a truncated last record
            let packed = try r.bytes(n)
            guard let raw = try? (packed as NSData).decompressed(using: .zlib) as Data, raw.count == width * height * 2 else { continue }
            let mm = raw.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
            frames.append(DepthFrame(deviceTime: t, width: width, height: height, millimetres: mm))
        }
        return (lens, frames)
    }
}

/// Appends depth frames to a .depth file as they arrive.
public final class DepthFileWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    public let lens: CameraLens
    public private(set) var frameCount = 0

    public init(url: URL, lens: CameraLens) throws {
        self.lens = lens
        FileManager.default.createFile(atPath: url.path, contents: DepthFile.header(lens: lens))
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    public func append(time: Double, millimetres: [UInt16]) {
        guard millimetres.count == lens.width * lens.height, let record = DepthFile.record(time: time, millimetres: millimetres) else { return }
        lock.lock(); defer { lock.unlock() }
        try? handle.write(contentsOf: record)
        frameCount += 1
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        try? handle.close()
    }
}

/// How much use a camera's depth sensor was during a take: whether it had readings where the
/// performer's body was, and whether they agree with where the solve put the body.
public struct DepthReport: Codable, Sendable, Equatable {
    public var cameraName: String
    public var depthFrames: Int
    /// Body joints that fell inside the depth picture, over all depth frames.
    public var jointsChecked: Int
    /// Of those, the ones the sensor had a reading for.
    public var jointsWithDepth: Int
    /// How far the body was from the camera, typically (metres, along the view axis).
    public var bodyDistance: Float?
    /// Typical gap between the sensor's reading at a joint and the tracked joint's distance.
    public var disagreementCM: Float?
    /// The share of each depth picture that had any reading, on average.
    public var filled: Float
    /// 95% of the readings were nearer than this (metres): the sensor's working reach here.
    public var reach: Float?

    public var coverage: Float { jointsChecked > 0 ? Float(jointsWithDepth) / Float(jointsChecked) : 0 }
}

public enum DepthCheck {
    /// The joints worth checking: the ones Vision and ARKit both place reliably.
    static let joints: [TrackedJoint] = BodyPoint.allCases.compactMap(\.joint).filter { $0 != .leftEye && $0 != .rightEye }

    /// `track` is the same camera's skeleton frames (world positions plus the camera transform
    /// they were seen from), on the same device clock as the depth frames.
    public static func measure(name: String, lens: CameraLens, depth: [DepthFrame], track: [SkeletonFrame]) -> DepthReport {
        var checked = 0, hit = 0
        var distances: [Float] = [], gaps: [Float] = [], readings: [Float] = [], filled: [Float] = []
        let times = track.map(\.deviceTime)
        var cursor = 0
        for (n, d) in depth.enumerated() {
            let valid = d.millimetres.reduce(0) { $0 + ($1 == 0 ? 0 : 1) }
            filled.append(Float(valid) / Float(max(1, d.millimetres.count)))
            // A thinned sample of the readings is plenty for the reach.
            if n % 3 == 0 {
                for i in stride(from: 0, to: d.millimetres.count, by: 37) where d.millimetres[i] != 0 {
                    readings.append(Float(d.millimetres[i]) / 1000)
                }
            }
            guard !times.isEmpty else { continue }
            while cursor + 1 < times.count && abs(times[cursor + 1] - d.deviceTime) <= abs(times[cursor] - d.deviceTime) { cursor += 1 }
            let f = track[cursor]
            guard f.bodyDetected, abs(f.deviceTime - d.deviceTime) < 0.12 else { continue }
            let toCamera = f.cameraTransform.inverse
            for j in joints where f.pose.isTracked(j) {
                let c = toCamera.transformPoint(f.pose[j])
                guard c.z < -0.05 else { continue }
                let x = Int((lens.fx * c.x / -c.z + lens.cx).rounded()), y = Int((lens.fy * -c.y / -c.z + lens.cy).rounded())
                guard x >= 0, y >= 0, x < d.width, y < d.height else { continue }
                checked += 1
                distances.append(-c.z)
                if let m = d.metres(x: x, y: y) {
                    hit += 1
                    gaps.append(abs(m - -c.z) * 100)
                }
            }
        }
        readings.sort()
        return DepthReport(cameraName: name, depthFrames: depth.count, jointsChecked: checked, jointsWithDepth: hit,
                           bodyDistance: distances.median(), disagreementCM: gaps.median(),
                           filled: filled.isEmpty ? 0 : filled.reduce(0, +) / Float(filled.count),
                           reach: readings.isEmpty ? nil : readings[min(readings.count - 1, Int(Float(readings.count) * 0.95))])
    }
}

/// How a camera's sensor picture has to be turned to show the performer upright, worked out
/// from the transform ARKit draws that picture with. The selfie camera is turned (and shown
/// mirrored) differently from the rear one, so this is read off ARKit instead of assumed.
public enum CameraTurn {
    /// `a, b, c, d` are the linear part of ARKit's display transform (normalised image → view,
    /// both with y down). Returns the clockwise turn in degrees and whether the view mirrors it.
    public static func upright(a: Double, b: Double, c: Double, d: Double) -> (degrees: Int, mirrored: Bool) {
        let mirrored = a * d - b * c < 0
        // Undo the mirror (a flip of the view's x) to leave a pure turn.
        let ax = mirrored ? -a : a
        if abs(ax) >= abs(b) { return (ax >= 0 ? 0 : 180, mirrored) }
        return (b > 0 ? 90 : 270, mirrored)
    }

    /// "portrait", "landscapeLeft"… as `CameraInfo.orientation` names that turn.
    public static func orientationName(degrees: Int) -> String {
        switch ((degrees % 360) + 360) % 360 {
        case 90: return "portrait"
        case 180: return "landscapeLeft"
        case 270: return "portraitUpsideDown"
        default: return "landscapeRight"
        }
    }

    /// A point in the upright picture's camera space (x right, y up, looking down -z) brought
    /// back into the sensor picture's camera space.
    public static func toSensor(_ p: Vec3, degrees: Int) -> Vec3 {
        switch ((degrees % 360) + 360) % 360 {
        case 90: return Vec3(-p.y, p.x, p.z)
        case 180: return Vec3(-p.x, -p.y, p.z)
        case 270: return Vec3(p.y, -p.x, p.z)
        default: return p
        }
    }

    /// A normalised point in the sensor picture (x right, y down) as it sits in the upright one.
    public static func toUpright(_ uv: SIMD2<Float>, degrees: Int) -> SIMD2<Float> {
        switch ((degrees % 360) + 360) % 360 {
        case 90: return SIMD2(1 - uv.y, uv.x)
        case 180: return SIMD2(1 - uv.x, 1 - uv.y)
        case 270: return SIMD2(uv.y, 1 - uv.x)
        default: return uv
        }
    }
}

/// Apple's Vision reports 17 body joints; Effigy tracks 32.
public enum VisionSkeleton {
    /// Places the joints Vision doesn't report (spine segments, collarbones, hand middles, toes,
    /// eyes) between the ones it does. They're left untracked, so fusion leans on other
    /// cameras for them. Expects a pose in a space with y up.
    public static func fillMissing(_ p: inout Pose) {
        func mix(_ a: TrackedJoint, _ b: TrackedJoint, _ w: Float) -> Vec3 { p[a] + (p[b] - p[a]) * w }
        p[.spine2] = mix(.hips, .neck1, 0.15)
        p[.spine3] = mix(.hips, .neck1, 0.3)
        if !p.isTracked(.spine4) { p[.spine4] = mix(.hips, .neck1, 0.45) }
        p[.spine5] = mix(.hips, .neck1, 0.6)
        p[.spine7] = mix(.hips, .neck1, 0.85)
        p[.neck3] = mix(.neck1, .head, 0.4)
        p[.neck4] = mix(.neck1, .head, 0.7)
        p[.leftShoulder] = mix(.neck1, .leftArm, 0.25)
        p[.rightShoulder] = mix(.neck1, .rightArm, 0.25)
        p[.leftHandMid] = p[.leftHand] + (p[.leftHand] - p[.leftForearm]) * 0.3
        p[.rightHandMid] = p[.rightHand] + (p[.rightHand] - p[.rightForearm]) * 0.3
        let fwd = p.forward
        p[.leftToes] = p[.leftFoot] + fwd * 0.12 - Vec3(0, 0.06, 0)
        p[.rightToes] = p[.rightFoot] + fwd * 0.12 - Vec3(0, 0.06, 0)
        p[.leftToesEnd] = p[.leftToes] + fwd * 0.05
        p[.rightToesEnd] = p[.rightToes] + fwd * 0.05
        let side = p.leftward
        p[.leftEye] = p[.head] + fwd * 0.08 + side * 0.03 + Vec3(0, 0.06, 0)
        p[.rightEye] = p[.head] + fwd * 0.08 - side * 0.03 + Vec3(0, 0.06, 0)
    }
}
