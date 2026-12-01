import EffigyKit
import Foundation
import simd

/// Everything that happens per skeleton frame, on one serial queue, away from the main actor:
/// live fusion, writing takes to disk, and collecting frames for calibration.
final class LiveEngine: @unchecked Sendable {
    struct Published: Sendable {
        var pose: Pose
        var frame: SolvedFrame
        var confidence: Float
        var rejected: [String]
        var weakJoints: [String: [TrackedJoint]]
        var delayMS: Double
        var devices: Int
    }

    /// A raw frame kept for calibration: device-world pose and its Mac time.
    struct Sample: Sendable {
        var macTime: Double
        var pose: Pose
        var camera: simd_float4x4
    }

    let queue = DispatchQueue(label: "effigy.live", qos: .userInteractive)
    var onPublish: (@Sendable (Published) -> Void)?
    var onCameraFrame: (@Sendable (String, SkeletonFrame) -> Void)?

    private let fusion = LiveFusion()
    private let liveLink = LiveLinkSender()
    private var liveLinkOn = false
    private var writers: [String: JointsFileWriter] = [:]
    private var lastPublish: Double = 0
    private var lastCameraPublish: [String: Double] = [:]
    private var collecting = false
    private var collected: [String: [Sample]] = [:]
    private var collectedFused: [Pose] = []

    func configure(calibrations: [String: DeviceCalibration], rest: RestSkeleton?) {
        queue.async {
            self.fusion.calibrations = calibrations
            self.fusion.rest = rest
        }
    }

    /// Turns the Unreal Live Link stream on or off.
    func configureLiveLink(enabled: Bool, host: String, port: Int, subject: String) {
        queue.async {
            self.liveLinkOn = enabled
            self.liveLink.configure(host: enabled ? host : "", port: UInt16(clamping: port), subject: subject)
        }
    }

    func setCalibrations(_ c: [String: DeviceCalibration]) {
        queue.async { self.fusion.calibrations = c }
    }

    func setRest(_ r: RestSkeleton?) {
        queue.async { self.fusion.rest = r }
    }

    /// How much fusion trusts a device (Mac webcams lower than phones).
    func setTrust(device: String, _ trust: Float) {
        queue.async { self.fusion.trust[device] = trust }
    }

    func remove(device: String) {
        queue.async { self.fusion.remove(device: device) }
    }

    func ingest(_ frame: SkeletonFrame, device: String, macTime: Double) {
        queue.async { self.process(frame, device: device, macTime: macTime) }
    }

    private func process(_ frame: SkeletonFrame, device: String, macTime: Double) {
        writers[device]?.append(frame)
        if collecting, frame.bodyDetected {
            collected[device, default: []].append(Sample(macTime: macTime, pose: frame.pose, camera: frame.cameraTransform))
        }
        let now = monotonicNow()
        if now - (lastCameraPublish[device] ?? 0) > 1.0 / 20 {
            lastCameraPublish[device] = now
            onCameraFrame?(device, frame)
        }
        guard let out = fusion.add(frame, device: device, macTime: macTime) else { return }
        if collecting { collectedFused.append(out.pose) }
        if liveLinkOn, let rest = fusion.rest { liveLink.send(out.frame, rest: rest, now: now) }
        if now - lastPublish > 1.0 / 30 {
            lastPublish = now
            onPublish?(Published(pose: out.pose, frame: out.frame, confidence: out.confidence, rejected: out.rejected,
                                 weakJoints: out.weakJoints, delayMS: max(0, (now - macTime) * 1000),
                                 devices: out.contributingDevices))
        }
    }

    // MARK: Recording

    /// Starts writing every device's frames to `<folder>/<file>`.
    func startRecording(files: [String: URL]) {
        queue.async {
            self.writers = files.compactMapValues { try? JointsFileWriter(url: $0) }
        }
    }

    func stopRecording(completion: @escaping @Sendable ([String: Int]) -> Void) {
        queue.async {
            var counts: [String: Int] = [:]
            for (id, w) in self.writers { counts[id] = w.frameCount; w.close() }
            self.writers.removeAll()
            completion(counts)
        }
    }

    // MARK: Calibration capture

    func startCollecting() {
        queue.async {
            self.collected.removeAll()
            self.collectedFused.removeAll()
            self.collecting = true
        }
    }

    func stopCollecting(completion: @escaping @Sendable ([String: [Sample]], [Pose]) -> Void) {
        queue.async {
            self.collecting = false
            completion(self.collected, self.collectedFused)
        }
    }
}
