import Foundation
import simd

/// How closely the solved body sits on the performer in the hero camera's own video
/// (One-to-One Shot Plan, S2). Errors are in pixels of a 1920-wide image, so the target means
/// the same thing whatever the phone recorded at.
public struct HeroMatch: Codable, Sendable, Equatable {
    public var cameraName: String
    public var medianPX: Float
    /// 95th percentile over measured frames.
    public var worstPX: Float
    /// Frames the body could be compared in, and how many of those were over the target.
    public var measuredFrames: Int
    public var framesOver: Int
    public var totalFrames: Int
    /// Error per output frame; -1 where the body wasn't seen well enough to compare.
    public var perFrame: [Float]

    /// A shot passes when its median error is under this (a starting target, tuned on real takes).
    public static let targetPX: Float = 8

    public var pass: Bool { measuredFrames > 0 && medianPX <= Self.targetPX }
    /// Share of the take the hero camera could be checked in.
    public var coverage: Float { totalFrames > 0 ? Float(measuredFrames) / Float(totalFrames) : 0 }
}

public enum HeroCheck {
    /// Projects the solved body through the camera, frame by frame, and compares it with where
    /// the final pass saw the body in that camera's video (Vision's 2D points).
    ///
    /// Vision's points and Effigy's joints aren't exactly the same spots on the body (a shoulder
    /// point against a shoulder joint), so a perfect solve still reads a few pixels.
    /// - Returns: nil when the camera has no 2D points for the take (the final pass hasn't run).
    public static func measure(take: ProcessedTake, camera: CameraTrack, name: String) -> HeroMatch? {
        let n = take.poses.count
        guard n > 0, !camera.keypoints.isEmpty, camera.lens.width > 0 else { return nil }
        let scale = 1920 / Float(camera.lens.width)
        // The body was lifted by the floor snap after it was measured; the camera wasn't.
        let lift = Vec3(0, take.floorShift, 0)
        let points = BodyPoint.allCases.compactMap { p in p.joint.map { (p.rawValue, $0) } }
        var cursors = [Int](repeating: 0, count: BodyPoint.count)
        var perFrame = [Float](repeating: -1, count: n)
        var measured: [Float] = []

        for k in 0..<n {
            let t = camera.clock.deviceTime(forMac: take.startMacTime + Double(k) / take.fps)
            guard let firstTime = camera.path.times.first, let lastTime = camera.path.times.last,
                  camera.path.times.count == 1 || (t >= firstTime - 0.05 && t <= lastTime + 0.05),
                  let world = camera.path.interpolated(at: t) else { continue }
            let snap = CameraSnapshot(id: camera.deviceID, lens: camera.lens, cameraToShared: camera.calibration.worldToShared * world)
            var errors: [Float] = []
            for (index, joint) in points {
                guard let seen = KeypointsFile.sample(camera.keypoints, index: index, at: t, cursor: &cursors[index]),
                      seen.z >= 0.3, take.poses[k].isTracked(joint),
                      let drawn = snap.project(take.poses[k][joint] - lift) else { continue }
                errors.append(simd_distance(drawn, SIMD2(seen.x, seen.y)) * scale)
            }
            guard errors.count >= 4, let e = errors.median() else { continue }
            perFrame[k] = e
            measured.append(e)
        }
        guard !measured.isEmpty else {
            return HeroMatch(cameraName: name, medianPX: 0, worstPX: 0, measuredFrames: 0, framesOver: 0, totalFrames: n, perFrame: perFrame)
        }
        return HeroMatch(cameraName: name, medianPX: measured.median() ?? 0, worstPX: measured.percentile(0.95) ?? 0,
                         measuredFrames: measured.count, framesOver: measured.filter { $0 > HeroMatch.targetPX }.count,
                         totalFrames: n, perFrame: perFrame.map { ($0 * 10).rounded() / 10 })
    }
}
