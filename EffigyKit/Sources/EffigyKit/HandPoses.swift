import Foundation

/// Hand shapes you can hold over part of a take, instead of (or on top of) what the cameras saw.
/// Most game hand animation is a few held poses — a weapon grip, a fist, an open hand — so this
/// covers combat and close-ups without gloves.
public enum HandPose: String, Codable, Sendable, CaseIterable, Identifiable {
    case relaxed, grip, fist, open, point, pinch, cupped

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .relaxed: return "Relaxed"
        case .grip: return "Weapon grip"
        case .fist: return "Fist"
        case .open: return "Open"
        case .point: return "Point"
        case .pinch: return "Pinch"
        case .cupped: return "Cupped"
        }
    }

    /// Curl per finger, thumb first (0 straight … 1 fully curled).
    public var curls: [Float] {
        switch self {
        case .relaxed: return [0.15, 0.20, 0.25, 0.30, 0.35]
        case .grip:    return [0.55, 0.75, 0.80, 0.80, 0.80]   // wrapped around a handle
        case .fist:    return [0.80, 1.00, 1.00, 1.00, 1.00]
        case .open:    return [0.00, 0.00, 0.00, 0.00, 0.00]
        case .point:   return [0.70, 0.05, 1.00, 1.00, 1.00]
        case .pinch:   return [0.45, 0.55, 0.30, 0.30, 0.30]
        case .cupped:  return [0.35, 0.45, 0.45, 0.45, 0.45]
        }
    }
}

/// One held hand pose: which hands, which pose, from when to when.
public struct HandPoseRegion: Codable, Sendable, Equatable, Identifiable {
    public enum Hands: String, Codable, Sendable, CaseIterable {
        case left, right, both
        public var title: String { self == .both ? "Both hands" : self == .left ? "Left hand" : "Right hand" }
        func includes(_ side: FingerRef.Side) -> Bool { self == .both || (self == .left) == (side == .left) }
    }

    public var id: UUID
    public var hands: Hands
    public var pose: HandPose
    /// Seconds from the start of the processed take.
    public var start: Double
    public var end: Double
    /// Seconds to ease in and out of the pose.
    public var blend: Double

    public init(id: UUID = UUID(), hands: Hands = .both, pose: HandPose = .grip, start: Double, end: Double, blend: Double = 0.12) {
        self.id = id; self.hands = hands; self.pose = pose; self.start = start; self.end = end; self.blend = blend
    }

    /// 0…1: how fully the pose applies at time t (eases in and out over `blend`).
    public func weight(at t: Double) -> Float {
        guard end > start, t > start - blend, t < end + blend else { return 0 }
        if t < start { return smooth(Float((t - (start - blend)) / max(blend, 1e-6))) }
        if t > end { return smooth(Float(((end + blend) - t) / max(blend, 1e-6))) }
        return 1
    }

    private func smooth(_ x: Float) -> Float {
        let c = min(1, max(0, x))
        return c * c * (3 - 2 * c)
    }
}

public enum HandPoseTrack {
    /// Lays held poses over the per-frame curls (from the cameras, or relaxed when there are
    /// none). Later regions win where they overlap.
    public static func apply(_ regions: [HandPoseRegion], to curls: [FingerCurls], frames: Int, fps: Double) -> [FingerCurls] {
        guard !regions.isEmpty, frames > 0 else { return curls }
        var out = curls.count == frames ? curls : Array(repeating: .relaxed, count: frames)
        for f in 0..<frames {
            let t = Double(f) / fps
            for r in regions {
                let w = r.weight(at: t)
                guard w > 0 else { continue }
                let target = r.pose.curls
                if r.hands.includes(.left) {
                    out[f].left = zip(out[f].left, target).map { $0 + ($1 - $0) * w }
                    if let b = out[f].leftBends { out[f].leftBends = blend(b, toward: target, w) }
                    if let s = out[f].leftSpreads { out[f].leftSpreads = s.map { $0 * (1 - w) } }
                }
                if r.hands.includes(.right) {
                    out[f].right = zip(out[f].right, target).map { $0 + ($1 - $0) * w }
                    if let b = out[f].rightBends { out[f].rightBends = blend(b, toward: target, w) }
                    if let s = out[f].rightSpreads { out[f].rightSpreads = s.map { $0 * (1 - w) } }
                }
            }
        }
        return out
    }

    /// Moves measured segment bends toward a pose's curls (curl × each segment's full bend).
    static func blend(_ bends: [Float], toward curls: [Float], _ w: Float) -> [Float] {
        bends.enumerated().map { k, v in
            let d = k / 3, s = k % 3
            let target = curls[d] * FingerRef.maxBend[d][s]
            let from = v.isNaN ? target : v
            return from + (target - from) * w
        }
    }
}
