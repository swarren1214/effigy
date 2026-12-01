import Foundation
import simd

/// The 19 body points Vision's 2D body pose reports, in a fixed order.
public enum BodyPoint: Int, CaseIterable, Sendable {
    case nose, leftEye, rightEye, leftEar, rightEar, neck
    case leftShoulder, rightShoulder, leftElbow, rightElbow, leftWrist, rightWrist
    case root, leftHip, rightHip, leftKnee, rightKnee, leftAnkle, rightAnkle

    public static let count = allCases.count

    /// The Effigy (ARKit) joint this point measures, where there's a clear match.
    public var joint: TrackedJoint? {
        switch self {
        case .leftEye: return .leftEye
        case .rightEye: return .rightEye
        case .neck: return .neck1
        case .leftShoulder: return .leftArm
        case .rightShoulder: return .rightArm
        case .leftElbow: return .leftForearm
        case .rightElbow: return .rightForearm
        case .leftWrist: return .leftHand
        case .rightWrist: return .rightHand
        case .root: return .hips
        case .leftHip: return .leftUpLeg
        case .rightHip: return .rightUpLeg
        case .leftKnee: return .leftLeg
        case .rightKnee: return .rightLeg
        case .leftAnkle: return .leftFoot
        case .rightAnkle: return .rightFoot
        case .nose, .leftEar, .rightEar: return nil
        }
    }

    /// Point pairs whose distance is a fixed bone length (used by the take solver).
    public static let bones: [(BodyPoint, BodyPoint)] = [
        (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist), (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist),
        (.leftHip, .leftKnee), (.leftKnee, .leftAnkle), (.rightHip, .rightKnee), (.rightKnee, .rightAnkle),
        (.leftShoulder, .rightShoulder), (.leftHip, .rightHip), (.leftEar, .rightEar)
    ]
}

/// The 21 points Vision's hand pose reports per hand, in a fixed order.
public enum HandPoint: Int, CaseIterable, Sendable {
    case wrist
    case thumbCMC, thumbMP, thumbIP, thumbTip
    case indexMCP, indexPIP, indexDIP, indexTip
    case middleMCP, middlePIP, middleDIP, middleTip
    case ringMCP, ringPIP, ringDIP, ringTip
    case littleMCP, littlePIP, littleDIP, littleTip

    public static let count = allCases.count

    /// Each finger's four points from base to tip, thumb first.
    public static let fingers: [[HandPoint]] = [
        [.thumbCMC, .thumbMP, .thumbIP, .thumbTip],
        [.indexMCP, .indexPIP, .indexDIP, .indexTip],
        [.middleMCP, .middlePIP, .middleDIP, .middleTip],
        [.ringMCP, .ringPIP, .ringDIP, .ringTip],
        [.littleMCP, .littlePIP, .littleDIP, .littleTip]
    ]
}

/// Everything one camera saw in one video frame: 2D points in the video's own pixels
/// (sensor orientation, x right, y down) with a confidence each; confidence 0 = not seen.
public struct KeypointFrame: Sendable, Equatable {
    public var deviceTime: Double
    /// x, y in pixels; z = confidence 0…1.
    public var body: [SIMD3<Float>]
    public var leftHand: [SIMD3<Float>]
    public var rightHand: [SIMD3<Float>]

    public init(deviceTime: Double,
                body: [SIMD3<Float>] = Array(repeating: .zero, count: BodyPoint.count),
                leftHand: [SIMD3<Float>] = Array(repeating: .zero, count: HandPoint.count),
                rightHand: [SIMD3<Float>] = Array(repeating: .zero, count: HandPoint.count)) {
        self.deviceTime = deviceTime; self.body = body; self.leftHand = leftHand; self.rightHand = rightHand
    }

    /// All points in one list: body, then left hand, then right hand.
    public var all: [SIMD3<Float>] { body + leftHand + rightHand }
    public static let pointCount = BodyPoint.count + 2 * HandPoint.count
    public static func leftHandIndex(_ p: HandPoint) -> Int { BodyPoint.count + p.rawValue }
    public static func rightHandIndex(_ p: HandPoint) -> Int { BodyPoint.count + HandPoint.count + p.rawValue }
}

/// <Cam>.keypoints: "EFK1", version, point count, then per frame the device time and every point.
public enum KeypointsFile {
    public enum FileError: Error { case badHeader }

    public static func write(_ frames: [KeypointFrame], to url: URL) throws {
        var w = BinaryWriter()
        w.bytes(Data("EFK1".utf8))
        w.u32(1)
        w.u32(UInt32(KeypointFrame.pointCount))
        w.u32(UInt32(frames.count))
        for f in frames {
            w.f64(f.deviceTime)
            for p in f.all { w.f32(p.x); w.f32(p.y); w.f32(p.z) }
        }
        try w.data.write(to: url, options: .atomic)
    }

    public static func read(_ url: URL) throws -> [KeypointFrame] {
        var r = BinaryReader(try Data(contentsOf: url))
        guard String(data: try r.bytes(4), encoding: .utf8) == "EFK1" else { throw FileError.badHeader }
        _ = try r.u32()
        let n = Int(try r.u32())
        let count = Int(try r.u32())
        guard n == KeypointFrame.pointCount else { throw FileError.badHeader }
        var out: [KeypointFrame] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            let t = try r.f64()
            var pts: [SIMD3<Float>] = []
            pts.reserveCapacity(n)
            for _ in 0..<n { pts.append(SIMD3(try r.f32(), try r.f32(), try r.f32())) }
            out.append(KeypointFrame(deviceTime: t, body: Array(pts[0..<BodyPoint.count]),
                                     leftHand: Array(pts[BodyPoint.count..<(BodyPoint.count + HandPoint.count)]),
                                     rightHand: Array(pts[(BodyPoint.count + HandPoint.count)...])))
        }
        return out
    }

    /// Point `index` (see `KeypointFrame.all`) at device time t, interpolated between the two
    /// nearest frames when both saw it. Nil when not seen or the gap is over 0.1 s.
    public static func sample(_ frames: [KeypointFrame], index: Int, at t: Double, cursor: inout Int) -> SIMD3<Float>? {
        guard let first = frames.first, let last = frames.last, t >= first.deviceTime - 0.02, t <= last.deviceTime + 0.02 else { return nil }
        while cursor + 1 < frames.count && frames[cursor + 1].deviceTime < t { cursor += 1 }
        let a = frames[cursor], b = frames[min(cursor + 1, frames.count - 1)]
        func pt(_ f: KeypointFrame) -> SIMD3<Float> {
            if index < BodyPoint.count { return f.body[index] }
            if index < BodyPoint.count + HandPoint.count { return f.leftHand[index - BodyPoint.count] }
            return f.rightHand[index - BodyPoint.count - HandPoint.count]
        }
        let pa = pt(a), pb = pt(b)
        let span = b.deviceTime - a.deviceTime
        if span <= 1e-6 || t <= a.deviceTime { return pa.z > 0 ? pa : nil }
        guard span < 0.1 else { return nil }
        if pa.z <= 0 || pb.z <= 0 {
            let near = abs(t - a.deviceTime) < abs(t - b.deviceTime) ? pa : pb
            return near.z > 0 && min(abs(t - a.deviceTime), abs(t - b.deviceTime)) < 0.02 ? near : nil
        }
        let w = Float(max(0, min(1, (t - a.deviceTime) / span)))
        return pa + (pb - pa) * w
    }
}
