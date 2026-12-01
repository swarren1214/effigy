import AVFoundation
import EffigyKit
import Foundation
import simd
import Vision

/// The final-quality pass for one camera: reads the device's full recording, runs Vision's 3D
/// body pose on its video to fill joints ARKit lost, and Vision's hand pose to measure how far
/// each finger is curled. Writes <Cam>.final.joints and <Cam>.hands.json next to the originals.
enum VisionPass {
    struct Result: Sendable {
        var framesChecked: Int
        var framesImproved: Int
        var jointsFilled: Int
        var handFrames: Int = 0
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
    ///   - cameraInfo / keypointsOutput: with both, every frame also gets Vision's 2D body and
    ///     hand points, written as <Cam>.keypoints for multi-camera solving (Phase B).
    static func run(video: URL, joints: URL, output: URL, handsOutput: URL? = nil,
                    cameraInfo: CameraInfo? = nil, keypointsOutput: URL? = nil, stride: Int = 2,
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
        var handOrientation: CGImagePropertyOrientation?
        var hands: [HandSample] = []
        var cursor = 0
        var firstPTS: Double?
        var keypoints: [KeypointFrame] = []
        if let cameraInfo { orientation = cgOrientation(cameraInfo.orientation); handOrientation = orientation }
        while let sample = out.copyNextSampleBuffer() {
            defer { index += 1 }
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if firstPTS == nil { firstPTS = t }
            if duration > 0, let f = firstPTS { progress(min(1, (t - f) / duration)) }

            // 2D points on every frame (cheap) for triangulation.
            if keypointsOutput != nil, let info = cameraInfo {
                keypoints.append(detect2D(pixels, info: info, time: t))
            }
            if index % max(1, stride) != 0 { continue }

            // Matching skeleton frame (timestamps are the same ARKit clock).
            while cursor + 1 < times.count && abs(times[cursor + 1] - t) <= abs(times[cursor] - t) { cursor += 1 }
            guard abs(times[cursor] - t) < 0.01 else { continue }
            let frame = frames[cursor]
            guard frame.bodyDetected else { continue }

            // Fingers: every checked frame.
            if handsOutput != nil, let found = detectHands(pixels, orientation: handOrientation ?? orientation) {
                handOrientation = found.1
                hands += found.0.map { var h = $0; h.deviceTime = times[cursor]; return h }
            }

            // Body: only worth it when ARKit lost something.
            guard frame.pose.tracked.contains(false) else { continue }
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
        if let handsOutput { try HandsFile(samples: hands).write(to: handsOutput) }
        if let keypointsOutput, !keypoints.isEmpty { try KeypointsFile.write(keypoints, to: keypointsOutput) }
        progress(1)
        return Result(framesChecked: checked, framesImproved: improved, jointsFilled: filled,
                      handFrames: Set(hands.map(\.deviceTime)).count)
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

    // MARK: Hands

    static let fingerJoints: [[VNHumanHandPoseObservation.JointName]] = [
        [.thumbMP, .thumbIP, .thumbTip],
        [.indexMCP, .indexPIP, .indexDIP, .indexTip],
        [.middleMCP, .middlePIP, .middleDIP, .middleTip],
        [.ringMCP, .ringPIP, .ringDIP, .ringTip],
        [.littleMCP, .littlePIP, .littleDIP, .littleTip]
    ]

    /// Finds up to two hands and measures each finger's curl. Hands Vision can't tell left from
    /// right are dropped rather than guessed. deviceTime is filled in by the caller.
    private static func detectHands(_ pixels: CVPixelBuffer, orientation: CGImagePropertyOrientation?) -> ([HandSample], CGImagePropertyOrientation)? {
        let candidates: [CGImagePropertyOrientation] = orientation.map { [$0] } ?? [.up, .right, .left]
        for o in candidates {
            let request = VNDetectHumanHandPoseRequest()
            request.maximumHandCount = 2
            let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: o, options: [:])
            guard (try? handler.perform([request])) != nil, let results = request.results, !results.isEmpty else { continue }
            // Normalised points are relative to the oriented image; square the pixels up.
            var w = Float(CVPixelBufferGetWidth(pixels)), h = Float(CVPixelBufferGetHeight(pixels))
            if [.left, .right, .leftMirrored, .rightMirrored].contains(o) { swap(&w, &h) }
            let aspect = w / max(1, h)
            var samples: [HandSample] = []
            for obs in results {
                let side: FingerRef.Side
                switch obs.chirality {
                case .left: side = .left
                case .right: side = .right
                default: continue
                }
                guard !samples.contains(where: { $0.side == side }) else { continue }
                var curls: [Float] = [], conf: [Float] = []
                for (d, names) in fingerJoints.enumerated() {
                    let pts = names.compactMap { try? obs.recognizedPoint($0) }
                    let c = pts.count == names.count ? pts.map(\.confidence).min() ?? 0 : 0
                    let flat = pts.map { SIMD2<Float>(Float($0.location.x) * aspect, Float($0.location.y)) }
                    if c > 0.3, let v = HandCurl.curl(flat, thumb: d == 0) {
                        curls.append(v); conf.append(c)
                    } else {
                        curls.append(FingerCurls.relaxedValue); conf.append(0)
                    }
                }
                guard conf.contains(where: { $0 > 0 }) else { continue }
                samples.append(HandSample(deviceTime: 0, side: side, curls: curls, confidence: conf))
            }
            if !samples.isEmpty { return (samples, o) }
        }
        return nil
    }

    // MARK: 2D points (Phase B)

    static func cgOrientation(_ name: String) -> CGImagePropertyOrientation {
        switch name {
        case "portrait": return .right
        case "portraitUpsideDown": return .left
        case "landscapeLeft": return .down
        default: return .up
        }
    }

    static let bodyNames: [VNHumanBodyPoseObservation.JointName] = [
        .nose, .leftEye, .rightEye, .leftEar, .rightEar, .neck,
        .leftShoulder, .rightShoulder, .leftElbow, .rightElbow, .leftWrist, .rightWrist,
        .root, .leftHip, .rightHip, .leftKnee, .rightKnee, .leftAnkle, .rightAnkle
    ]

    static let handNames: [VNHumanHandPoseObservation.JointName] = [
        .wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip,
        .indexMCP, .indexPIP, .indexDIP, .indexTip, .middleMCP, .middlePIP, .middleDIP, .middleTip,
        .ringMCP, .ringPIP, .ringDIP, .ringTip, .littleMCP, .littlePIP, .littleDIP, .littleTip
    ]

    /// Vision's 2D body and hand points for one frame, in the video's own pixels (sensor
    /// orientation, scaled to the camera info's size so they match the lens).
    static func detect2D(_ pixels: CVPixelBuffer, info: CameraInfo, time: Double) -> KeypointFrame {
        var kf = KeypointFrame(deviceTime: time)
        let body = VNDetectHumanBodyPoseRequest()
        let hands = VNDetectHumanHandPoseRequest()
        hands.maximumHandCount = 2
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: cgOrientation(info.orientation), options: [:])
        guard (try? handler.perform([body, hands])) != nil else { return kf }
        let bw = CVPixelBufferGetWidth(pixels), bh = CVPixelBufferGetHeight(pixels)
        let sx = Float(info.width) / Float(max(1, bw)), sy = Float(info.height) / Float(max(1, bh))
        func place(_ x: CGFloat, _ y: CGFloat, _ c: Float) -> SIMD3<Float> {
            let s = SensorMapping.sensorPixel(SIMD2(Float(x), Float(y)), orientation: info.orientation, width: bw, height: bh)
            return SIMD3(s.x * sx, s.y * sy, c)
        }
        // The most confident person.
        if let ob = body.results?.max(by: { $0.confidence < $1.confidence }) {
            for (i, name) in bodyNames.enumerated() {
                guard let p = try? ob.recognizedPoint(name), p.confidence > 0.1 else { continue }
                kf.body[i] = place(p.location.x, p.location.y, Float(p.confidence))
            }
        }
        for ob in hands.results ?? [] {
            let left: Bool
            switch ob.chirality {
            case .left: left = true
            case .right: left = false
            default: continue
            }
            for (i, name) in handNames.enumerated() {
                guard let p = try? ob.recognizedPoint(name), p.confidence > 0.1 else { continue }
                let v = place(p.location.x, p.location.y, Float(p.confidence))
                if left { kf.leftHand[i] = v } else { kf.rightHand[i] = v }
            }
        }
        return kf
    }
}
