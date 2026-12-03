import AVFoundation
import CoreVideo
import EffigyKit
import Vision
import simd

/// Body tracking for the selfie camera. ARKit only tracks bodies with the rear camera, so the
/// front one uses Apple's Vision 3D body pose instead: 17 joints, a few times a second.
enum SelfieTracker {
    /// Vision's 17 joints mapped onto Effigy's tracked joints (the same map the Mac uses).
    static let map: [(VNHumanBodyPose3DObservation.JointName, TrackedJoint)] = [
        (.root, .hips), (.spine, .spine4), (.centerShoulder, .neck1), (.centerHead, .head),
        (.leftShoulder, .leftArm), (.leftElbow, .leftForearm), (.leftWrist, .leftHand),
        (.rightShoulder, .rightArm), (.rightElbow, .rightForearm), (.rightWrist, .rightHand),
        (.leftHip, .leftUpLeg), (.leftKnee, .leftLeg), (.leftAnkle, .leftFoot),
        (.rightHip, .rightUpLeg), (.rightKnee, .rightLeg), (.rightAnkle, .rightFoot)
    ]

    static func orientation(degrees: Int) -> CGImagePropertyOrientation {
        switch degrees {
        case 90: return .right
        case 180: return .down
        case 270: return .left
        default: return .up
        }
    }

    /// Joints in the sensor picture's camera space (x right, y up, looking down -z), or nil
    /// when nobody was found. `degrees` is the clockwise turn that shows the picture upright.
    static func detect(_ pixels: CVPixelBuffer, degrees: Int) -> [TrackedJoint: Vec3]? {
        let request = VNDetectHumanBodyPose3DRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: orientation(degrees: degrees), options: [:])
        guard (try? handler.perform([request])) != nil, let obs = request.results?.first else { return nil }
        // Joint positions are relative to the body's root; cameraOriginMatrix places the camera
        // in that same space, so its inverse brings joints into camera space.
        let toCamera = obs.cameraOriginMatrix.inverse
        var found: [TrackedJoint: Vec3] = [:]
        for (vj, ej) in map {
            guard let p = try? obs.recognizedPoint(vj) else { continue }
            found[ej] = toCamera.transformPoint(p.position.translation)
        }
        guard !found.isEmpty else { return nil }
        // Effigy's camera space looks down -Z. If the joints came out behind the camera, the
        // convention is the other way round: turn them 180° about Y.
        if let mz = found.values.map(\.z).median(), mz > 0 {
            for (k, v) in found { found[k] = Vec3(-v.x, v.y, -v.z) }
        }
        // Vision saw the upright picture; the camera transform belongs to the sensor picture.
        for (k, v) in found { found[k] = CameraTurn.toSensor(v, degrees: degrees) }
        return found
    }

    /// The depth sensor's reading as a small grid of millimetres with the lens that fits it.
    /// `videoLens` is the fallback when the depth data carries no calibration of its own.
    static func grid(_ depth: AVDepthData, videoLens: CameraLens, maxWidth: Int = 320) -> (lens: CameraLens, millimetres: [UInt16])? {
        let data = depth.depthDataType == kCVPixelFormatType_DepthFloat32 ? depth : depth.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let map = data.depthDataMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), row = CVPixelBufferGetBytesPerRow(map)
        guard w > 0, h > 0 else { return nil }
        let step = max(1, Int((Double(w) / Double(maxWidth)).rounded(.up)))
        let outW = (w + step - 1) / step, outH = (h + step - 1) / step
        var mm = [UInt16](repeating: 0, count: outW * outH)
        for oy in 0..<outH {
            let line = base.advanced(by: oy * step * row).assumingMemoryBound(to: Float32.self)
            for ox in 0..<outW {
                let v = line[ox * step]
                if v.isFinite, v > 0 { mm[oy * outW + ox] = UInt16(min(65_535, v * 1000)) }
            }
        }
        var lens: CameraLens
        if let cal = data.cameraCalibrationData, cal.intrinsicMatrixReferenceDimensions.width > 0 {
            let s = Float(outW) / Float(cal.intrinsicMatrixReferenceDimensions.width)
            let k = cal.intrinsicMatrix
            lens = CameraLens(fx: k[0][0] * s, fy: k[1][1] * s, cx: k[2][0] * s, cy: k[2][1] * s, width: outW, height: outH)
        } else {
            let s = Float(outW) / Float(max(1, videoLens.width))
            lens = CameraLens(fx: videoLens.fx * s, fy: videoLens.fy * s, cx: Float(outW) / 2, cy: Float(outH) / 2, width: outW, height: outH)
        }
        lens.k1 = 0; lens.k2 = 0
        return (lens, mm)
    }
}
