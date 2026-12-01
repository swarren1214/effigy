import ARKit
import simd
import CoreImage
import EffigyKit
import UIKit

/// Runs ARKit body tracking and turns each frame into an Effigy SkeletonFrame.
/// All ARSession callbacks arrive on `queue`, off the main thread.
final class BodyCapture: NSObject, ARSessionDelegate, @unchecked Sendable {
    let session = ARSession()
    let queue = DispatchQueue(label: "effigy.capture", qos: .userInteractive)

    /// New frame ready (called on `queue`).
    var onFrame: ((SkeletonFrame) -> Void)?
    /// A JPEG preview ready to stream (called on `queue`).
    var onPreview: ((Data) -> Void)?
    /// The floor marker's transform in this device's world (called on `queue`).
    var onMarker: ((simd_float4x4) -> Void)?
    /// ARKit stopped or couldn't start, with a reason to show (called on `queue`).
    var onFailure: ((String) -> Void)?
    /// Audio for the recorder (called on `queue`).
    var onAudio: ((CMSampleBuffer) -> Void)?
    /// Every camera frame for the recorder (called on `queue`).
    /// Every camera frame for recording, with what's needed to overlay the skeleton on it later.
    var onVideo: ((CVPixelBuffer, TimeInterval, simd_float3x3, String) -> Void)?

    // Settings the UI and the Mac can change. Read on `queue`.
    var interfaceOrientation: UIInterfaceOrientation = .portrait
    var previewFPS: Double = 12
    var previewMaxWidth: CGFloat = 640
    var streamingPreview = true

    private(set) var fps: Float = 0
    private(set) var lastFrame: SkeletonFrame?
    private(set) var markerSeen = false

    private var jointIndices: [Int] = []
    private var seq: UInt32 = 0
    private var lastPreview: TimeInterval = 0
    private var fpsWindow: [TimeInterval] = []
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    override init() {
        super.init()
        session.delegate = self
        session.delegateQueue = queue
        let def = ARSkeletonDefinition.defaultBody3D
        jointIndices = TrackedJoint.allCases.map { def.index(for: ARSkeleton.JointName(rawValue: $0.rawValue)) }
    }

    func run() {
        let config = ARBodyTrackingConfiguration()
        config.automaticSkeletonScaleEstimationEnabled = true
        config.providesAudioData = true
        if let marker = FloorMarker.makeImage() {
            let ref = ARReferenceImage(marker, orientation: .up, physicalWidth: CGFloat(Calibration.markerSize))
            ref.name = "effigy-floor-marker"
            config.detectionImages = [ref]
            config.maximumNumberOfTrackedImages = 1
        }
        // Highest frame rate the camera offers at a reasonable resolution.
        if let format = ARBodyTrackingConfiguration.supportedVideoFormats
            .sorted(by: { ($0.framesPerSecond, -$0.imageResolution.width) > ($1.framesPerSecond, -$1.imageResolution.width) })
            .first {
            config.videoFormat = format
        }
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    static func orientationName(_ o: UIInterfaceOrientation) -> String {
        switch o {
        case .portraitUpsideDown: return "portraitUpsideDown"
        case .landscapeLeft: return "landscapeLeft"
        case .landscapeRight: return "landscapeRight"
        default: return "portrait"
        }
    }

    func pause() { session.pause() }

    func session(_ session: ARSession, didFailWithError error: Error) {
        let code = (error as? ARError)?.code
        switch code {
        case .cameraUnauthorized:
            onFailure?("Camera access is off. Turn it on in Settings → Effigy Camera.")
        case .unsupportedConfiguration:
            onFailure?("This device can't track a body.")
        case .sensorUnavailable, .sensorFailed:
            onFailure?("The camera isn't available right now. Close other camera apps and try again.")
        default:
            onFailure?("Tracking stopped: \(error.localizedDescription)")
        }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        onFailure?("Tracking paused — another app is using the camera, or Effigy Camera isn't full screen.")
    }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let t = frame.timestamp
        fpsWindow.append(t)
        fpsWindow.removeAll { t - $0 > 1 }
        fps = Float(fpsWindow.count)

        onVideo?(frame.capturedImage, t, frame.camera.intrinsics, Self.orientationName(interfaceOrientation))

        let orientedSize = Self.orientedSize(frame.camera.imageResolution, interfaceOrientation)
        var pose = Pose.empty
        var points = [SIMD2<Float>](repeating: .zero, count: TrackedJoint.count)
        var detected = false
        if let body = frame.anchors.compactMap({ $0 as? ARBodyAnchor }).first {
            detected = body.isTracked
            let skeleton = body.skeleton
            let models = skeleton.jointModelTransforms
            for (k, idx) in jointIndices.enumerated() where idx != NSNotFound && idx < models.count {
                let world = body.transform * models[idx]
                let p = world.translation
                pose.positions[k] = p
                pose.tracked[k] = skeleton.isJointTracked(idx)
                let s = frame.camera.projectPoint(p, orientation: interfaceOrientation, viewportSize: orientedSize)
                points[k] = SIMD2(Float(s.x / orientedSize.width), Float(s.y / orientedSize.height))
            }
        }
        markerSeen = false
        for case let image as ARImageAnchor in frame.anchors where image.isTracked {
            markerSeen = true
            onMarker?(image.transform)
        }
        seq &+= 1
        let sf = SkeletonFrame(seq: seq, deviceTime: t, pose: pose, imagePoints: points,
                               cameraTransform: frame.camera.transform, bodyDetected: detected)
        lastFrame = sf
        onFrame?(sf)

        if streamingPreview, t - lastPreview >= 1 / previewFPS {
            lastPreview = t
            if let jpeg = preview(frame.capturedImage) { onPreview?(jpeg) }
        }
    }

    func session(_ session: ARSession, didOutputAudioSampleBuffer audioSampleBuffer: CMSampleBuffer) {
        onAudio?(audioSampleBuffer)
    }

    // MARK: Helpers

    static func orientedSize(_ size: CGSize, _ o: UIInterfaceOrientation) -> CGSize {
        o.isPortrait ? CGSize(width: size.height, height: size.width) : size
    }

    static func imageOrientation(_ o: UIInterfaceOrientation) -> CGImagePropertyOrientation {
        switch o {
        case .portrait: return .right
        case .portraitUpsideDown: return .left
        case .landscapeLeft: return .down
        default: return .up
        }
    }

    private func preview(_ buffer: CVPixelBuffer) -> Data? {
        var image = CIImage(cvPixelBuffer: buffer).oriented(Self.imageOrientation(interfaceOrientation))
        let scale = min(1, previewMaxWidth / image.extent.width)
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return ciContext.jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.5])
    }
}
