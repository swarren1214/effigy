import Foundation
import simd

/// One device's recording of a take, with what's needed to place it in shared space and time.
public struct DeviceTrack: Sendable {
    public var deviceID: String
    public var frames: [SkeletonFrame]
    public var clock: ClockMapping
    public var calibration: DeviceCalibration
    /// Finger curls from the final pass (empty until it has run).
    public var hands: [HandSample]
    /// How much fusion trusts this device (Mac webcams lower than phones).
    public var trust: Float

    public init(deviceID: String, frames: [SkeletonFrame], clock: ClockMapping, calibration: DeviceCalibration,
                hands: [HandSample] = [], trust: Float = 1) {
        self.deviceID = deviceID; self.frames = frames; self.clock = clock; self.calibration = calibration
        self.hands = hands; self.trust = trust
    }
}

public struct ProcessedTake: Sendable {
    public var fps: Double
    /// Fused, cleaned poses in shared space, one per output frame.
    public var poses: [Pose]
    public var frames: [SolvedFrame]
    public var rest: RestSkeleton
    public var contacts: FootContacts
    public var quality: QualityReport
    /// Per device, the share of output frames it contributed to (for the timeline's coverage bars).
    public var coverage: [String: [Bool]]
    /// Mac-clock time of output frame 0 (to line up audio).
    public var startMacTime: Double
    /// Finger curls per frame; empty when no camera's final pass found hands.
    public var curls: [FingerCurls] = []
    /// How accurate the take is (Phase A).
    public var accuracy: AccuracyReport?
    /// How far up (metres) floor snap moved the take; recorded cameras move with it.
    public var floorShift: Float = 0
    public var duration: Double { Double(max(0, poses.count - 1)) / fps }
}

public enum TakeProcessor {

    /// Fuses every device's recording onto one timeline, cleans it up and solves the skeleton.
    /// - Parameter rest: the performer's measured proportions (from a T-pose); measured from
    ///   the take itself when nil.
    /// - Parameter multiView: cameras with 2D keypoints from the final pass. With two or more,
    ///   the body is triangulated from every camera's image and solved over the whole take
    ///   (Phases B and C) instead of relying on each phone's own 3D.
    /// - Parameter cameraNames: device ID → camera name, for the accuracy report.
    public static func process(tracks: [DeviceTrack], settings: CleanupSettings, rest: RestSkeleton?,
                               fps: Double = 60, handPoses: [HandPoseRegion] = [],
                               multiView: [CameraTrack] = [], cameraNames: [String: String] = [:]) -> ProcessedTake? {
        let usable = tracks.filter { $0.frames.count > 2 }
        guard !usable.isEmpty else { return nil }

        // Put every frame on the Mac clock; the take spans the time all devices overlap
        // (or the union when a device dropped out briefly — gaps just get no weight).
        let timed: [(DeviceTrack, [Double])] = usable.map { t in (t, t.frames.map { t.clock.macTime(forDevice: $0.deviceTime) }) }
        let start = timed.map { $0.1.first! }.min()!
        let end = timed.map { $0.1.last! }.max()!
        let trimStart = start + settings.trimStart
        let trimEnd = settings.trimEnd.map { start + $0 } ?? end
        guard trimEnd > trimStart else { return nil }
        let count = Int(((trimEnd - trimStart) * fps).rounded(.down)) + 1

        var fused: [Pose] = []
        var coverage: [String: [Bool]] = [:]
        var swaps = 0
        var previous: Pose?
        var cursors = [Int](repeating: 0, count: timed.count)
        for i in 0..<count {
            let t = trimStart + Double(i) / fps
            var obs: [CameraObservation] = []
            for (k, (track, times)) in timed.enumerated() {
                guard let s = sample(track: track, times: times, at: t, cursor: &cursors[k]) else {
                    coverage[track.deviceID, default: []].append(false)
                    continue
                }
                coverage[track.deviceID, default: []].append(true)
                let m = track.calibration.worldToShared
                obs.append(CameraObservation(deviceID: track.deviceID, pose: s.0.transformed(by: m),
                                             cameraPosition: m.transformPoint(s.1), trust: track.trust))
            }
            if let r = Fusion.fuse(obs, reference: previous) {
                swaps += r.rejected.count
                fused.append(r.pose)
                previous = r.pose
            } else {
                fused.append(previous ?? .empty)
            }
        }

        // Phases B and C: triangulate every camera's 2D detections and solve the whole take.
        var solveResult: TakeSolver.Result?
        var measured = 0
        var multiHands: [FingerCurls]?
        let views = multiView.filter { !$0.keypoints.isEmpty }
        if views.count >= 2 {
            let frames = MultiView.triangulate(views, start: trimStart, fps: fps, count: fused.count)
            let result = TakeSolver.solve(frames)
            let merged = TakeSolver.merge(result.points, into: fused)
            if merged.measured > fused.count / 4 {
                fused = merged.poses
                measured = merged.measured
                solveResult = result
                multiHands = handsFrom(result.points)
            }
        }

        let stretch = Cleanup.boneStretch(fused)
        let steadiness = Accuracy.boneSteadiness(fused)
        var poses = fused
        if settings.smoothing { poses = OfflineSmoothing.smooth(poses, fps: fps, strength: settings.smoothingStrength) }
        var floorShift: Float = 0
        if settings.floorSnap {
            floorShift = Cleanup.floorOffset(poses)
            poses = Cleanup.floorSnap(poses)
        }
        let contacts = Cleanup.detectContacts(poses, fps: fps)
        if settings.footLocking { poses = Cleanup.lockFeet(poses, contacts: contacts, strength: settings.footLockStrength) }

        let restSkeleton = rest ?? SkeletonSolver.measureRest(from: poses)
        let handTracks = usable.map { t in t.hands.map { (time: t.clock.macTime(forDevice: $0.deviceTime), sample: $0) } }
        let captured = handTracks.allSatisfy(\.isEmpty) ? [] : HandCurl.resample(handTracks, start: trimStart, fps: fps, count: poses.count)
        var handBase = captured
        if let mh = multiHands {
            // Measured fingers win where a hand was seen by two cameras; curls fill the rest.
            handBase = (0..<poses.count).map { f in
                var c = f < captured.count ? captured[f] : FingerCurls.relaxed
                if f < mh.count {
                    let m = mh[f]
                    if m.leftBends != nil { c.left = m.left; c.leftBends = m.leftBends; c.leftSpreads = m.leftSpreads }
                    if m.rightBends != nil { c.right = m.right; c.rightBends = m.rightBends; c.rightSpreads = m.rightSpreads }
                }
                return c
            }
        }
        let curls = HandPoseTrack.apply(handPoses, to: handBase, frames: poses.count, fps: fps)
        var solved: [SolvedFrame] = []
        var prev: SolvedFrame?
        for (i, p) in poses.enumerated() {
            let f = SkeletonSolver.solve(pose: p, rest: restSkeleton, rootMotion: settings.rootMotion, previous: prev,
                                         curls: i < curls.count ? curls[i] : nil)
            solved.append(f)
            prev = f
        }
        let quality = QualityReport(boneStretchCM: stretch,
                                    footSlideCMPerSecond: Cleanup.footSlide(solved, contacts: contacts, fps: fps),
                                    swapsDropped: swaps)
        var take = ProcessedTake(fps: fps, poses: poses, frames: solved, rest: restSkeleton, contacts: contacts,
                                 quality: quality, coverage: coverage, startMacTime: trimStart)
        take.curls = curls
        take.floorShift = floorShift
        let named: ([String: Float]) -> [String: Float] = { d in
            Dictionary(uniqueKeysWithValues: d.map { (cameraNames[$0.key] ?? $0.key, $0.value) })
        }
        take.accuracy = AccuracyReport(
            method: solveResult == nil ? "fused" : "multi-view", cameras: usable.count,
            reprojectionPX: solveResult?.medianErrorPX,
            cameraPX: named(solveResult?.cameraErrorPX ?? [:]),
            jointPX: Dictionary(uniqueKeysWithValues: (solveResult?.pointErrorPX ?? [:]).compactMap { k, v in
                BodyPoint(rawValue: k).map { ("\($0)", v) } }),
            boneSteadinessCM: steadiness, footSlideCMPerSecond: quality.footSlideCMPerSecond,
            measuredShare: poses.isEmpty ? 0 : Float(measured) / Float(poses.count),
            markerTouchCM: Accuracy.markerTouch(poses))
        return take
    }

    /// Finger angles per frame from the solved hand points (Phase F).
    static func handsFrom(_ points: [[Vec3?]]) -> [FingerCurls] {
        points.map { frame in
            var c = FingerCurls.relaxed
            let left = HandPoint.allCases.map { frame[KeypointFrame.leftHandIndex($0)] }
            let right = HandPoint.allCases.map { frame[KeypointFrame.rightHandIndex($0)] }
            if let l = HandSolver.solve(left) {
                c.leftBends = l.bends
                c.leftSpreads = l.spreads
                c.left = curls(from: l.bends)
            }
            if let r = HandSolver.solve(right) {
                c.rightBends = r.bends
                c.rightSpreads = r.spreads
                c.right = curls(from: r.bends)
            }
            return c
        }
    }

    /// A single curl per finger from its segment bends (for anything that only reads curls).
    static func curls(from bends: [Float]) -> [Float] {
        (0..<5).map { d in
            var sum: Float = 0, maxSum: Float = 0
            for s in 0..<3 where !bends[d * 3 + s].isNaN {
                sum += bends[d * 3 + s]
                maxSum += FingerRef.maxBend[d][s]
            }
            return maxSum > 0 ? min(1, sum / maxSum) : FingerCurls.relaxedValue
        }
    }

    /// Linear interpolation between the two frames around time `t`. Nil in gaps over 0.1 s or
    /// when the body wasn't detected.
    static func sample(track: DeviceTrack, times: [Double], at t: Double, cursor: inout Int) -> (Pose, Vec3)? {
        guard let first = times.first, let last = times.last, t >= first - 0.02, t <= last + 0.02 else { return nil }
        while cursor + 1 < times.count && times[cursor + 1] < t { cursor += 1 }
        let a = cursor, b = min(cursor + 1, times.count - 1)
        let fa = track.frames[a], fb = track.frames[b]
        guard fa.bodyDetected || fb.bodyDetected else { return nil }
        if times[b] - times[a] > 0.1 { return nil }
        let span = times[b] - times[a]
        let w = span > 0 ? Float(max(0, min(1, (t - times[a]) / span))) : 0
        var pose = fa.pose
        for j in 0..<TrackedJoint.count {
            pose.positions[j] = simd_mix(fa.pose.positions[j], fb.pose.positions[j], Vec3(repeating: w))
            pose.tracked[j] = fa.pose.tracked[j] && fb.pose.tracked[j]
        }
        let cam = simd_mix(fa.cameraTransform.translation, fb.cameraTransform.translation, Vec3(repeating: w))
        return (pose, cam)
    }
}
