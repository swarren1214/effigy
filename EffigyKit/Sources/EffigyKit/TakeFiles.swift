import Foundation

/// Clock mapping saved with each take so recordings can be put on the Mac's timeline later.
public struct ClockMapping: Codable, Sendable, Equatable {
    public var offset: Double
    public var drift: Double
    public var anchor: Double
    public init(offset: Double, drift: Double, anchor: Double) { self.offset = offset; self.drift = drift; self.anchor = anchor }
    public func macTime(forDevice t: Double) -> Double { t + offset + drift * (t - anchor) }
    public static let identity = ClockMapping(offset: 0, drift: 0, anchor: 0)
}

extension ClockSync {
    public var mapping: ClockMapping { ClockMapping(offset: offset, drift: drift, anchor: anchorTime) }
}

public struct TakeDevice: Codable, Sendable, Equatable {
    public var deviceID: String
    public var cameraName: String
    public var colorIndex: Int
    public var clock: ClockMapping
    /// Files received from the device (names inside the take folder).
    public var files: [String]

    public init(deviceID: String, cameraName: String, colorIndex: Int, clock: ClockMapping, files: [String]) {
        self.deviceID = deviceID; self.cameraName = cameraName; self.colorIndex = colorIndex; self.clock = clock; self.files = files
    }
}

/// A take's GEM-X reading (One-to-One Shot Plan, S3): one camera's video read again by NVIDIA
/// GEM-X and saved as `<Cam>.gemx.joints`.
public struct GemXReport: Codable, Sendable, Equatable {
    public var cameraID: String
    public var frames: Int
    /// How long GEM-X took.
    public var seconds: Double
    /// Solve the take from GEM-X's reading of this camera instead of the phone's own tracking.
    public var use: Bool
    /// The shot match (typical and worst-5% px) from just before GEM-X was first used, to compare.
    public var matchBeforePX: Float?
    public var worstBeforePX: Float?

    public init(cameraID: String, frames: Int, seconds: Double, use: Bool, matchBeforePX: Float? = nil, worstBeforePX: Float? = nil) {
        self.cameraID = cameraID; self.frames = frames; self.seconds = seconds; self.use = use
        self.matchBeforePX = matchBeforePX; self.worstBeforePX = worstBeforePX
    }
}

public enum TakeStatus: String, Codable, Sendable {
    case recording, receiving, processing, ready, failed
}

/// take.json
public struct TakeInfo: Codable, Sendable, Equatable {
    public var name: String
    public var createdAt: Date
    public var macStartTime: Double
    public var macStopTime: Double?
    public var devices: [TakeDevice]
    public var rating: Int = 0
    public var cleanup = CleanupSettings()
    public var status: TakeStatus = .recording
    public var quality: QualityReport?
    public var duration: Double?
    public var exportedAs: String?
    public var note: String?
    /// Dialogue recorded on the Mac (file name in the take folder) and when it started (Mac clock).
    public var audioFile: String?
    public var audioStartMac: Double?
    /// The Live Link Face slate and take started with this take, if a face device was used.
    public var faceSlate: String?
    public var faceTake: Int?
    /// Wall-clock start, for lining up with Live Link Face's NTP timecode.
    public var wallClockStart: Date?
    /// Set once the final-quality pass (full recordings + Vision second opinion) has run.
    public var finalPassDone: Bool?
    public var finalPassNote: String?
    /// Held hand poses (weapon grip, fist, …) laid over the captured fingers.
    public var handPoses: [HandPoseRegion]?
    /// The camera (device ID) whose recorded movement and lens are sent to Unreal as a Cine
    /// Camera with the take; nil = none.
    public var shotCameraID: String?
    /// Send that camera's video too, as a reference plate (nil = yes).
    public var shotPlate: Bool?
    /// How the MetaHuman follows the performer in Unreal: "positions" (hips and feet stay over
    /// the performer's, so the shot frames the same) or "pose" (the plain retarget). Nil = positions
    /// when a camera is sent with the take, pose otherwise.
    public var retargetMode: String?
    /// Set once GEM-X has read one of the take's cameras.
    public var gemx: GemXReport?

    public init(name: String, createdAt: Date, macStartTime: Double, devices: [TakeDevice]) {
        self.name = name; self.createdAt = createdAt; self.macStartTime = macStartTime; self.devices = devices
    }
}

/// `.joints` files: every skeleton frame a device produced during a take, exactly as streamed.
/// Layout: "EFJ1", UInt16 joint count, then length-prefixed joint names, then length-prefixed
/// SkeletonFrame records (UInt32 little-endian length + encoded frame).
public enum JointsFile {
    static let magic = Data("EFJ1".utf8)

    public static func header() -> Data {
        var w = BinaryWriter()
        w.bytes(magic)
        w.u16(UInt16(TrackedJoint.count))
        for j in TrackedJoint.allCases {
            let n = Data(j.rawValue.utf8)
            w.u8(UInt8(n.count))
            w.bytes(n)
        }
        return w.data
    }

    public static func record(_ frame: SkeletonFrame) -> Data {
        let body = frame.encoded()
        var w = BinaryWriter()
        w.u32(UInt32(body.count))
        w.bytes(body)
        return w.data
    }

    public enum ReadError: Error { case notAJointsFile, jointMismatch }

    public static func read(_ url: URL) throws -> [SkeletonFrame] {
        let data = try Data(contentsOf: url)
        var r = BinaryReader(data)
        guard try r.bytes(4) == magic else { throw ReadError.notAJointsFile }
        let count = Int(try r.u16())
        var names: [String] = []
        for _ in 0..<count {
            let n = Int(try r.u8())
            names.append(String(decoding: try r.bytes(n), as: UTF8.self))
        }
        guard names == TrackedJoint.allCases.map(\.rawValue) else { throw ReadError.jointMismatch }
        var frames: [SkeletonFrame] = []
        while r.remaining >= 4 {
            let len = Int(try r.u32())
            guard r.remaining >= len else { break }   // a truncated last record (app quit mid-write)
            if let f = try? SkeletonFrame(decoding: try r.bytes(len)) { frames.append(f) }
        }
        return frames
    }
}

/// Appends frames to a .joints file as they arrive.
public final class JointsFileWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    public private(set) var frameCount = 0

    public init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: JointsFile.header())
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    public func append(_ frame: SkeletonFrame) {
        lock.lock(); defer { lock.unlock() }
        try? handle.write(contentsOf: JointsFile.record(frame))
        frameCount += 1
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        try? handle.close()
    }
}
