import Foundation
import simd

/// Phase A: how accurate a take is, measured — saved as accuracy.json in the take folder.
public struct AccuracyReport: Codable, Sendable, Equatable {
    /// "multi-view" (2D detections triangulated across cameras) or "fused" (phones' own 3D).
    public var method: String
    public var cameras: Int
    /// Median reprojection error over every sighting (pixels); nil without keypoints.
    public var reprojectionPX: Float?
    /// Per camera name: median reprojection error (pixels).
    public var cameraPX: [String: Float]
    /// Per body point name: median reprojection error (pixels).
    public var jointPX: [String: Float]
    /// How much measured bone lengths wander over the take (cm, mean standard deviation).
    public var boneSteadinessCM: Float
    /// Planted-foot slide (cm/s).
    public var footSlideCMPerSecond: Float
    /// Share of frames where the body was measured by two or more cameras.
    public var measuredShare: Float
    /// Floor-marker touch test: the closest a hand came to the marker centre (cm).
    public var markerTouchCM: Float?
    /// Comparison with an imported reference capture, when there is one.
    public var reference: ReferenceComparison?
    /// How closely the solve sits on the performer in the take's hero camera, when it has one
    /// and the final pass has run.
    public var hero: HeroMatch?

    public init(method: String, cameras: Int, reprojectionPX: Float?, cameraPX: [String: Float], jointPX: [String: Float],
                boneSteadinessCM: Float, footSlideCMPerSecond: Float, measuredShare: Float, markerTouchCM: Float?,
                reference: ReferenceComparison? = nil) {
        self.method = method; self.cameras = cameras; self.reprojectionPX = reprojectionPX; self.cameraPX = cameraPX
        self.jointPX = jointPX; self.boneSteadinessCM = boneSteadinessCM; self.footSlideCMPerSecond = footSlideCMPerSecond
        self.measuredShare = measuredShare; self.markerTouchCM = markerTouchCM; self.reference = reference
    }

    /// Targets from the accuracy plan; a number past its target is flagged in the app.
    public enum Target {
        public static let reprojectionPX: Float = 4
        public static let boneSteadinessCM: Float = 0.5
        public static let footSlideCMPerSecond: Float = 1
        public static let markerTouchCM: Float = 2
        public static let referenceCM: Float = 3
    }

    public static func read(_ url: URL) -> AccuracyReport? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AccuracyReport.self, from: d)
    }

    public func write(to url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(self).write(to: url, options: .atomic)
    }
}

public enum Accuracy {
    /// Mean, over the main limb bones, of each bone length's standard deviation across the take
    /// (cm), measured on the poses before the skeleton fixes the lengths.
    public static func boneSteadiness(_ poses: [Pose]) -> Float {
        let pairs: [(TrackedJoint, TrackedJoint)] = [
            (.leftArm, .leftForearm), (.leftForearm, .leftHand), (.rightArm, .rightForearm), (.rightForearm, .rightHand),
            (.leftUpLeg, .leftLeg), (.leftLeg, .leftFoot), (.rightUpLeg, .rightLeg), (.rightLeg, .rightFoot)
        ]
        var sds: [Float] = []
        for (a, b) in pairs {
            let ds = poses.filter { $0.isTracked(a) && $0.isTracked(b) }.map { simd_distance($0[a], $0[b]) }
            guard ds.count > 10 else { continue }
            let mean = ds.reduce(0, +) / Float(ds.count)
            let v = ds.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(ds.count)
            sds.append(sqrt(v))
        }
        return sds.isEmpty ? 0 : sds.reduce(0, +) / Float(sds.count) * 100
    }

    /// The closest either hand came to the floor marker's centre (the shared origin), in cm.
    /// Only meaningful when the performer touched the marker during the take.
    public static func markerTouch(_ poses: [Pose]) -> Float? {
        var best = Float.infinity
        for p in poses {
            for j in [TrackedJoint.leftHandMid, .rightHandMid] where p.isTracked(j) {
                best = min(best, simd_length(p[j]))
            }
        }
        return best < 0.3 ? best * 100 : nil
    }
}
