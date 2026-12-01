import AVFoundation
import CoreImage
import EffigyKit
import Foundation
import simd
import Vision

/// A camera attached to the Mac (USB webcam, Continuity Camera, the built-in camera) used as
/// one more angle. Body tracking runs on the Mac with Vision; its timestamps are already on the
/// Mac clock, so it needs no clock sync. Its place in the room comes from refining calibration
/// with a take that phones also saw (BundleAdjust.place).
final class MacCameraSource: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let id: String
    let deviceName: String
    let session = AVCaptureSession()

    /// Called on the capture queue.
    var onFrame: ((SkeletonFrame) -> Void)?
    var onPreview: ((CGImage) -> Void)?
    var onStatus: ((DeviceStatus) -> Void)?

    private let device: AVCaptureDevice
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "effigy.maccamera", qos: .userInitiated)
    private let ci = CIContext()
    private var seq: UInt32 = 0
    private var lastPreview: Double = 0
    private var lastDetect: Double = 0
    private var detecting = false
    private var frameTimes: [Double] = []
    private var bodyTracked = false
    private var trackedJoints = 0

    // Recording (capture queue only)
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var infoURL: URL?
    private var started = false

    static func idFor(_ device: AVCaptureDevice) -> String { "mac-" + device.uniqueID }

    /// Cameras attached to this Mac.
    static func available() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                         mediaType: .video, position: .unspecified).devices
    }

    init?(device: AVCaptureDevice) {
        self.device = device
        id = Self.idFor(device)
        deviceName = device.localizedName
        super.init()
        session.beginConfiguration()
        session.sessionPreset = .high
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return nil }
        session.addInput(input)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { return nil }
        session.addOutput(output)
        session.commitConfiguration()
    }

    func start() { queue.async { self.session.startRunning() } }
    func stop() { queue.async { self.session.stopRunning() } }

    /// Lens from the camera's field of view: a pinhole with the centre in the middle. Body
    /// calibration refines the focal length.
    private func lens(width: Int, height: Int) -> CameraLens {
        let fov = Float(device.activeFormat.videoFieldOfView) * .pi / 180
        let f = Float(width) / 2 / tan(max(0.2, fov) / 2)
        return CameraLens(fx: f, fy: f, cx: Float(width) / 2, cy: Float(height) / 2, width: width, height: height)
    }

    // MARK: Recording

    func startRecording(folder: URL, stem: String) {
        queue.async {
            let url = folder.appendingPathComponent("\(stem).mov")
            try? FileManager.default.removeItem(at: url)
            guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }
            let dims = CMVideoFormatDescriptionGetDimensions(self.device.activeFormat.formatDescription)
            let i = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(dims.width), AVVideoHeightKey: Int(dims.height)
            ])
            i.expectsMediaDataInRealTime = true
            guard w.canAdd(i) else { return }
            w.add(i)
            self.writer = w
            self.input = i
            self.adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: nil)
            self.infoURL = folder.appendingPathComponent("\(stem).camera.json")
            self.started = false
        }
    }

    func stopRecording(completion: @escaping @Sendable () -> Void) {
        queue.async {
            guard let w = self.writer else { completion(); return }
            self.writer = nil
            if self.started {
                self.input?.markAsFinished()
                w.finishWriting { completion() }
            } else {
                w.cancelWriting()
                completion()
            }
        }
    }

    // MARK: Frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        frameTimes.append(t)
        frameTimes.removeAll { t - $0 > 1 }

        if let w = writer, let a = adaptor, let i = input {
            if !started, w.startWriting() {
                w.startSession(atSourceTime: CMTime(seconds: t, preferredTimescale: 1_000_000))
                started = true
                let l = lens(width: width, height: height)
                let info = CameraInfo(fx: l.fx, fy: l.fy, cx: l.cx, cy: l.cy, width: width, height: height,
                                      videoStart: t, orientation: "landscapeRight")
                if let url = infoURL { try? info.write(to: url) }
            }
            if started, i.isReadyForMoreMediaData {
                a.append(pixels, withPresentationTime: CMTime(seconds: t, preferredTimescale: 1_000_000))
            }
        }

        if t - lastPreview > 1.0 / 12 {
            lastPreview = t
            let scale = 640 / CGFloat(max(1, width))
            let img = CIImage(cvPixelBuffer: pixels).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            if let cg = ci.createCGImage(img, from: img.extent) { onPreview?(cg) }
            onStatus?(DeviceStatus(battery: -1, charging: true, thermal: 0, fps: Float(frameTimes.count),
                                   bodyTracked: bodyTracked, trackedJoints: trackedJoints, markerSeen: false,
                                   recording: writer != nil, paused: false))
        }

        // Vision's 3D body pose is heavy: about 10 times a second, skipping frames while busy.
        guard !detecting, t - lastDetect > 0.1 else { return }
        lastDetect = t
        detecting = true
        defer { detecting = false }
        detect(pixels, time: t, lens: lens(width: width, height: height))
    }

    /// Vision's 17 joints mapped onto Effigy's tracked joints (same as the final pass).
    static let map: [(VNHumanBodyPose3DObservation.JointName, TrackedJoint)] = [
        (.root, .hips), (.spine, .spine4), (.centerShoulder, .neck1), (.centerHead, .head),
        (.leftShoulder, .leftArm), (.leftElbow, .leftForearm), (.leftWrist, .leftHand),
        (.rightShoulder, .rightArm), (.rightElbow, .rightForearm), (.rightWrist, .rightHand),
        (.leftHip, .leftUpLeg), (.leftKnee, .leftLeg), (.leftAnkle, .leftFoot),
        (.rightHip, .rightUpLeg), (.rightKnee, .rightLeg), (.rightAnkle, .rightFoot)
    ]

    /// Vision has no spine segments, collarbones, hand middles, toes or eyes: place them between
    /// the joints it does have (left untracked, so fusion leans on the phones for them).
    static func fillMissing(_ p: inout Pose) {
        func mix(_ a: TrackedJoint, _ b: TrackedJoint, _ w: Float) -> Vec3 { p[a] + (p[b] - p[a]) * w }
        p[.spine2] = mix(.hips, .neck1, 0.15)
        p[.spine3] = mix(.hips, .neck1, 0.3)
        if !p.isTracked(.spine4) { p[.spine4] = mix(.hips, .neck1, 0.45) }
        p[.spine5] = mix(.hips, .neck1, 0.6)
        p[.spine7] = mix(.hips, .neck1, 0.85)
        p[.neck3] = mix(.neck1, .head, 0.4)
        p[.neck4] = mix(.neck1, .head, 0.7)
        p[.leftShoulder] = mix(.neck1, .leftArm, 0.25)
        p[.rightShoulder] = mix(.neck1, .rightArm, 0.25)
        p[.leftHandMid] = p[.leftHand] + (p[.leftHand] - p[.leftForearm]) * 0.3
        p[.rightHandMid] = p[.rightHand] + (p[.rightHand] - p[.rightForearm]) * 0.3
        let fwd = p.forward
        p[.leftToes] = p[.leftFoot] + fwd * 0.12 - Vec3(0, 0.06, 0)
        p[.rightToes] = p[.rightFoot] + fwd * 0.12 - Vec3(0, 0.06, 0)
        p[.leftToesEnd] = p[.leftToes] + fwd * 0.05
        p[.rightToesEnd] = p[.rightToes] + fwd * 0.05
        let side = p.leftward
        p[.leftEye] = p[.head] + fwd * 0.08 + side * 0.03 + Vec3(0, 0.06, 0)
        p[.rightEye] = p[.head] + fwd * 0.08 - side * 0.03 + Vec3(0, 0.06, 0)
    }

    private func detect(_ pixels: CVPixelBuffer, time: Double, lens: CameraLens) {
        let request = VNDetectHumanBodyPose3DRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up, options: [:])
        var pose = Pose.empty
        var points = [SIMD2<Float>](repeating: .zero, count: TrackedJoint.count)
        var found = false
        if (try? handler.perform([request])) != nil, let obs = request.results?.first {
            // Joint positions are relative to the body's root; cameraOriginMatrix places the
            // camera in that same space, so its inverse brings joints into camera space.
            let toCamera = obs.cameraOriginMatrix.inverse
            var cameraSpace: [TrackedJoint: Vec3] = [:]
            for (vj, ej) in Self.map {
                guard let p = try? obs.recognizedPoint(vj) else { continue }
                cameraSpace[ej] = toCamera.transformPoint(p.position.translation)
            }
            // Effigy's camera space looks down -Z. If the joints came out behind the camera,
            // the convention is the other way round: turn them 180° about Y.
            let zs = cameraSpace.values.map(\.z)
            if let mz = zs.median(), mz > 0 {
                for (k, v) in cameraSpace { cameraSpace[k] = Vec3(-v.x, v.y, -v.z) }
            }
            for (j, p) in cameraSpace {
                pose[j] = p
                pose.tracked[j.index] = true
                if let u = lens.project(p) {
                    points[j.index] = SIMD2(u.x / Float(lens.width), u.y / Float(lens.height))
                }
            }
            found = !cameraSpace.isEmpty
            if found { Self.fillMissing(&pose) }
        }
        bodyTracked = found
        trackedJoints = pose.tracked.filter { $0 }.count
        seq &+= 1
        onFrame?(SkeletonFrame(seq: seq, deviceTime: time, pose: pose, imagePoints: points,
                               cameraTransform: matrix_identity_float4x4, bodyDetected: found))
    }
}
