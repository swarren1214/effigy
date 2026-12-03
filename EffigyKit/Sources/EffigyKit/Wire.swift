import Foundation
import simd

// MARK: - Control messages (JSON)

public struct DeviceHello: Codable, Sendable {
    public var deviceID: String
    public var name: String
    public var model: String
    public var isPad: Bool
    public var hasLiDAR: Bool
    public var appVersion: String
    /// True when this device already holds a pairing key for the Mac it is connecting to.
    public var pairedWithMac: Bool
    /// SHA-256(publicKey ‖ nonce) for a new pairing, sent before the Mac reveals its key.
    public var commitment: Data?

    public init(deviceID: String, name: String, model: String, isPad: Bool, hasLiDAR: Bool, appVersion: String, pairedWithMac: Bool, commitment: Data?) {
        self.deviceID = deviceID; self.name = name; self.model = model; self.isPad = isPad
        self.hasLiDAR = hasLiDAR; self.appVersion = appVersion; self.pairedWithMac = pairedWithMac; self.commitment = commitment
    }
}

public struct DeviceStatus: Codable, Sendable, Equatable {
    public var battery: Float            // 0…1, -1 unknown
    public var charging: Bool
    public var thermal: Int              // ProcessInfo.ThermalState raw value
    public var fps: Float
    public var bodyTracked: Bool
    public var trackedJoints: Int
    public var markerSeen: Bool
    public var recording: Bool
    public var paused: Bool              // e.g. iPad multitasking took the app off screen

    public init(battery: Float, charging: Bool, thermal: Int, fps: Float, bodyTracked: Bool, trackedJoints: Int, markerSeen: Bool, recording: Bool, paused: Bool) {
        self.battery = battery; self.charging = charging; self.thermal = thermal; self.fps = fps
        self.bodyTracked = bodyTracked; self.trackedJoints = trackedJoints; self.markerSeen = markerSeen
        self.recording = recording; self.paused = paused
    }
}

public struct TakeFileInfo: Codable, Sendable, Hashable {
    public var take: String
    public var file: String
    public var bytes: Int64
    public init(take: String, file: String, bytes: Int64) { self.take = take; self.file = file; self.bytes = bytes }
}

public struct FileChunkHeader: Codable, Sendable {
    public var take: String
    public var file: String
    public var offset: Int64
    public var total: Int64
    public init(take: String, file: String, offset: Int64, total: Int64) {
        self.take = take; self.file = file; self.offset = offset; self.total = total
    }
}

public enum ControlMessage: Codable, Sendable {
    // Device → Mac
    case hello(DeviceHello)
    case pairReveal(publicKey: Data, nonce: Data)
    case pairConfirm(proof: Data)
    case authResponse(nonce: Data, proof: Data)
    case status(DeviceStatus)
    case markerSighting(transform: [Float])
    case pong(id: UInt32, deviceTime: Double)
    case takeFinished(take: String, files: [TakeFileInfo])
    case fileDone(take: String, file: String)
    case error(String)
    /// The record button on a camera: asks the Mac to start (or stop) the take on every camera.
    /// The Mac stays in charge, so all cameras still start from its `startTake`.
    case requestRecording(start: Bool)

    // Mac → device
    case macHello(macID: String, macName: String)
    case pairChallenge(macID: String, macName: String, publicKey: Data)
    case pairAccepted(proof: Data)
    case pairRejected(reason: String)
    case authChallenge(macID: String, macName: String, nonce: Data)
    case authAccepted(proof: Data)
    case assign(cameraName: String, colorIndex: Int)
    case ping(id: UInt32)
    case startTake(take: String)
    case stopTake
    case sendFiles(take: String)
    case setPreview(fps: Int, maxWidth: Int)
    case calibrateMarker(on: Bool)
    /// The Mac's answer when it can't do what a camera's record button asked.
    case recordRefused(reason: String)
}

// MARK: - Skeleton frames (binary, ~750 bytes)

public struct SkeletonFrame: Sendable {
    public var seq: UInt32
    /// Device clock: ARFrame.timestamp (seconds of device uptime).
    public var deviceTime: Double
    /// Joint positions in the device's ARKit world space (metres), TrackedJoint order.
    public var pose: Pose
    /// Joint positions projected into the camera image, normalised 0…1 (x right, y down),
    /// in the orientation the preview is sent in. Used for live-wall overlays.
    public var imagePoints: [SIMD2<Float>]
    /// Camera pose in ARKit world space.
    public var cameraTransform: simd_float4x4
    public var bodyDetected: Bool

    public init(seq: UInt32, deviceTime: Double, pose: Pose, imagePoints: [SIMD2<Float>], cameraTransform: simd_float4x4, bodyDetected: Bool) {
        self.seq = seq; self.deviceTime = deviceTime; self.pose = pose; self.imagePoints = imagePoints
        self.cameraTransform = cameraTransform; self.bodyDetected = bodyDetected
    }

    public func encoded() -> Data {
        var w = BinaryWriter()
        w.u32(seq)
        w.f64(deviceTime)
        w.u8(bodyDetected ? 1 : 0)
        var mask: UInt64 = 0
        for (i, t) in pose.tracked.enumerated() where t { mask |= 1 << UInt64(i) }
        w.u64(mask)
        for p in pose.positions { w.f32(p.x); w.f32(p.y); w.f32(p.z) }
        for p in imagePoints { w.f32(p.x); w.f32(p.y) }
        for f in floats(of: cameraTransform) { w.f32(f) }
        return w.data
    }

    public init(decoding data: Data) throws {
        var r = BinaryReader(data)
        seq = try r.u32()
        deviceTime = try r.f64()
        bodyDetected = try r.u8() == 1
        let mask = try r.u64()
        var positions: [Vec3] = []
        var tracked: [Bool] = []
        for i in 0..<TrackedJoint.count {
            positions.append(Vec3(try r.f32(), try r.f32(), try r.f32()))
            tracked.append(mask & (1 << UInt64(i)) != 0)
        }
        pose = Pose(positions: positions, tracked: tracked)
        var pts: [SIMD2<Float>] = []
        for _ in 0..<TrackedJoint.count { pts.append(SIMD2(try r.f32(), try r.f32())) }
        imagePoints = pts
        var m: [Float] = []
        for _ in 0..<16 { m.append(try r.f32()) }
        cameraTransform = matrixFromFloats(m)
    }
}

// MARK: - Binary helpers (little-endian)

public struct BinaryWriter {
    public private(set) var data = Data()
    public init() {}
    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    public mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    public mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    public mutating func f32(_ v: Float) { u32(v.bitPattern) }
    public mutating func f64(_ v: Double) { u64(v.bitPattern) }
    public mutating func bytes(_ d: Data) { data.append(d) }
}

public struct BinaryReader {
    public enum ReadError: Error { case outOfData }
    private let data: Data
    public private(set) var offset: Int
    public init(_ data: Data) { self.data = data; offset = data.startIndex }
    public var remaining: Int { data.endIndex - offset }

    private mutating func take(_ n: Int) throws -> Data {
        guard offset + n <= data.endIndex else { throw ReadError.outOfData }
        defer { offset += n }
        return data.subdata(in: offset..<(offset + n))
    }
    private mutating func int<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let d = try take(MemoryLayout<T>.size)
        var v: T = 0
        _ = withUnsafeMutableBytes(of: &v) { d.copyBytes(to: $0) }
        return T(littleEndian: v)
    }
    public mutating func u8() throws -> UInt8 { try int(UInt8.self) }
    public mutating func u16() throws -> UInt16 { try int(UInt16.self) }
    public mutating func u32() throws -> UInt32 { try int(UInt32.self) }
    public mutating func u64() throws -> UInt64 { try int(UInt64.self) }
    public mutating func f32() throws -> Float { Float(bitPattern: try u32()) }
    public mutating func f64() throws -> Double { Double(bitPattern: try u64()) }
    public mutating func bytes(_ n: Int) throws -> Data { try take(n) }
    public mutating func rest() -> Data { (try? take(remaining)) ?? Data() }
}

// MARK: - Framing

/// Kinds of payload inside an encrypted frame.
public enum PayloadKind: UInt8, Sendable {
    case control = 1
    case skeleton = 2
    case preview = 3
    case fileChunk = 4
}

public enum Wire {
    public static let serviceType = "_effigy._tcp"
    public static let protocolVersion = 1
    /// Outer frame: [UInt32 big-endian length][UInt8 0 = plaintext control, 1 = encrypted][body].
    public static let plaintextFlag: UInt8 = 0
    public static let encryptedFlag: UInt8 = 1

    public static func fileChunkPayload(header: FileChunkHeader, bytes: Data) -> Data {
        let h = (try? JSONEncoder().encode(header)) ?? Data()
        var w = BinaryWriter()
        w.u32(UInt32(h.count))
        w.bytes(h)
        w.bytes(bytes)
        return w.data
    }

    public static func decodeFileChunk(_ data: Data) throws -> (FileChunkHeader, Data) {
        var r = BinaryReader(data)
        let n = Int(try r.u32())
        let header = try JSONDecoder().decode(FileChunkHeader.self, from: try r.bytes(n))
        return (header, r.rest())
    }
}
