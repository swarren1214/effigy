import AVFoundation
import EffigyKit
import Foundation
import simd
import Vision

/// The final-quality pass for one camera: reads the device's full recording, runs Vision's 3D
/// body pose on its video, and fills joints ARKit lost in the matching skeleton frames.
/// Writes <Cam>.final.joints next to the originals.
enum VisionPass {
    struct Result: Sendable {
        var framesChecked: Int
        var framesImproved: Int
        var jointsFilled: Int
    }

    /// Vision's 17 joints mapped onto Effigy's tracked joints.
    static let map: [(VNHumanBodyPose3DObservation.JointName, TrackedJoint)] = [
        (.root, .hips), (.spine, .spine4), (.centerShoulder, .neck1), (.centerHead, .head),
        (.leftShoulder, .leftArm), (.leftElbow, .leftForearm), (.leftWrist, .leftHand),
        (.rightShoulder, .rightArm), (.rightElbow, .rightForearm), (.rightWrist, .rightHand),
        (.leftHip, .leftUpLeg), (.leftKnee, .leftLeg), (.leftAnkle, .leftFoot),
        (.rightHip, .rightUpLeg), (.rightKnee, .rightLeg), (.rightAnkle, .rightFoot)
    ]

    /// - Parameters:
    ///   - video: the device's .mov (presentation times are ARKit frame timestamps).
    ///   - joints: the device's .joints.
    ///   - output: where to write the improved .joints.
    ///   - stride: run Vision on every n-th video frame (2 = half rate).
    ///   - progress: 0…1, called from a background thread.
    static func run(video: URL, joints: URL, output: URL, stride: Int = 2,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> Result {
        var frames = try JointsFile.read(joints)
        guard !frames.isEmpty else { return Result(framesChecked: 0, framesImproved: 0, jointsFilled: 0) }
        let times = frames.map(\.deviceTime)

        let asset = AVURLAsset(url: video)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "Effigy", code: 1, userInfo: [NSLocalizedDescriptionKey: "No video in \(video.lastPathComponent)"])
        }
        let duration = try await asset.load(.duration).seconds
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw reader.error ?? NSError(domain: "Effigy", code: 2) }

        var checked = 0, improved = 0, filled = 0, index = 0
        var orientation: CGImagePropertyOrientation?
        var cursor = 0
        var firstPTS: Double?
        while let sample = out.copyNextSampleBuffer() {
            defer { index += 1 }
            if index % max(1, stride) != 0 { continue }
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if firstPTS == nil { firstPTS = t }
            if duration > 0, let f = firstPTS { progress(min(1, (t - f) / duration)) }

            // Matching skeleton frame (timestamps are the same ARKit clock).
            while cursor + 1 < times.count && abs(times[cursor + 1] - t) <= abs(times[cursor] - t) { cursor += 1 }
            guard abs(times[cursor] - t) < 0.01 else { continue }
            let frame = frames[cursor]
            // Only worth it when ARKit lost something.
            guard frame.bodyDetected, frame.pose.tracked.contains(false) else { continue }
            checked += 1

            guard let found = detect(pixels, orientation: orientation) else { continue }
            let obs = found.0
            orientation = found.1
            var other: [TrackedJoint: Vec3] = [:]
            for (vj, ej) in map {
                guard let p = try? obs.recognizedPoint(vj) else { continue }
                other[ej] = p.position.translation
            }
            guard let merged = SecondOpinion.merge(arkit: frame.pose, other: other), merged.1 > 0 else { continue }
            frames[cursor].pose = merged.0
            improved += 1
            filled += merged.1
        }
        if reader.status == .failed { throw reader.error ?? NSError(domain: "Effigy", code: 3) }

        let writer = try JointsFileWriter(url: output)
        for f in frames { writer.append(f) }
        writer.close()
        progress(1)
        return Result(framesChecked: checked, framesImproved: improved, jointsFilled: filled)
    }

    /// Runs Vision's 3D body pose. The phone records in the sensor's landscape orientation, so
    /// when the performer was filmed in portrait the first try finds nothing; the orientation that
    /// works is remembered for the rest of the video.
    private static func detect(_ pixels: CVPixelBuffer, orientation: CGImagePropertyOrientation?) -> (VNHumanBodyPose3DObservation, CGImagePropertyOrientation)? {
        let candidates: [CGImagePropertyOrientation] = orientation.map { [$0] } ?? [.up, .right, .left]
        for o in candidates {
            let request = VNDetectHumanBodyPose3DRequest()
            let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: o, options: [:])
            guard (try? handler.perform([request])) != nil, let obs = request.results?.first else { continue }
            return (obs, o)
        }
        return nil
    }
}
