import Foundation
import simd

/// Where the performer's hips, feet and hands were in every frame, and when feet and hands were
/// planted, sent beside the animation as `<Asset>.contacts.json` (One-to-One Shot Plan, S4).
///
/// A retarget onto a character with different proportions scales how far the body travels and
/// lets the feet drift, so a shot that was framed on the performer no longer frames the
/// character. With these, Unreal's importer can put the character's hips and feet back over the
/// performer's on the ground, and hold a hand where it was resting on something.
public struct ContactGoals: Codable, Sendable, Equatable {
    /// How the character follows the performer.
    public enum Mode: String, Codable, Sendable, CaseIterable {
        /// Hips and feet stay over the performer's, so the shot frames the same. Framing wins.
        case positions
        /// The plain retarget: the pose is kept and travel scales with the character. Proportions win.
        case pose
    }

    public var version = 1
    public var mode: Mode
    public var fps: Double
    /// Per frame [x, y, z], Effigy space (y up, metres), the same space as the animation.
    public var pelvis: [[Float]]
    public var footLeft: [[Float]]
    public var footRight: [[Float]]
    public var handLeft: [[Float]]
    public var handRight: [[Float]]
    /// Frame ranges [first, last] while that foot or hand was planted.
    public var footLeftSpans: [[Int]]
    public var footRightSpans: [[Int]]
    public var handLeftSpans: [[Int]]
    public var handRightSpans: [[Int]]
    /// The performer's hip-to-ankle length (metres).
    public var legLength: Float
    /// Body points for the importer's axis check, as with the shot camera.
    public var reference: [ShotCamera.Reference]

    public var frameCount: Int { pelvis.count }

    /// Nil when the take is too short or its skeleton lacks the bones.
    public static func build(take: ProcessedTake, mode: Mode) -> ContactGoals? {
        let n = take.frames.count
        guard n >= 2 else { return nil }
        let names = ["pelvis", "foot_l", "foot_r", "hand_l", "hand_r", "thigh_l", "calf_l"]
        let idx = names.compactMap { EffigySkeleton.index(of: $0) }
        guard idx.count == names.count else { return nil }
        func track(_ i: Int) -> [Vec3] { take.frames.map { $0.worldPositions[i] } }
        let pelvis = track(idx[0]), footL = track(idx[1]), footR = track(idx[2]), handL = track(idx[3]), handR = track(idx[4])
        let first = take.frames[0].worldPositions
        let leg = simd_distance(first[idx[5]], first[idx[6]]) + simd_distance(first[idx[6]], first[idx[1]])
        func list(_ v: [Vec3]) -> [[Float]] { v.map { [$0.x, $0.y, $0.z] } }
        func spans(_ r: [ClosedRange<Int>]) -> [[Int]] {
            r.filter { $0.lowerBound < n }.map { [max(0, $0.lowerBound), min(n - 1, $0.upperBound)] }
        }
        return ContactGoals(mode: mode, fps: take.fps, pelvis: list(pelvis), footLeft: list(footL), footRight: list(footR),
                            handLeft: list(handL), handRight: list(handR),
                            footLeftSpans: spans(take.contacts.left), footRightSpans: spans(take.contacts.right),
                            handLeftSpans: spans(handSpans(hand: handL, pelvis: pelvis, fps: take.fps)),
                            handRightSpans: spans(handSpans(hand: handR, pelvis: pelvis, fps: take.fps)),
                            legLength: leg, reference: ShotCamera.references(take))
    }

    /// When a hand was resting on something: it stayed put for a while, and either the body
    /// moved meanwhile (leaning, pushing, holding on) or it was down at the floor. A hand that is
    /// merely still beside a still body isn't a contact, so it is left to the pose.
    public static func handSpans(hand: [Vec3], pelvis: [Vec3], fps: Double,
                                 stillSpeed: Float = 0.10, minSeconds: Double = 0.4,
                                 bodyMove: Float = 0.08, floorHeight: Float = 0.25) -> [ClosedRange<Int>] {
        let n = min(hand.count, pelvis.count)
        guard n >= 2, fps > 0 else { return [] }
        let minFrames = max(2, Int((minSeconds * fps).rounded()))
        var out: [ClosedRange<Int>] = []
        var start: Int?
        func close(_ end: Int) {
            guard let s = start else { return }
            start = nil
            guard end - s + 1 >= minFrames else { return }
            // Still means still as a whole, not just slow frame to frame.
            let anchor = hand[s]
            guard (s...end).allSatisfy({ simd_distance(hand[$0], anchor) < 0.06 }) else { return }
            let moved = (s...end).map { simd_distance(Vec3(pelvis[$0].x, 0, pelvis[$0].z), Vec3(pelvis[s].x, 0, pelvis[s].z)) }.max() ?? 0
            let height = (s...end).map { hand[$0].y }.reduce(0, +) / Float(end - s + 1)
            if moved >= bodyMove || height < floorHeight { out.append(s...end) }
        }
        for k in 1..<n {
            let speed = simd_distance(hand[k], hand[k - 1]) * Float(fps)
            if speed < stillSpeed {
                if start == nil { start = k - 1 }
            } else {
                close(k - 1)
            }
        }
        close(n - 1)
        return out
    }

    public func encoded() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return try enc.encode(self)
    }
}
