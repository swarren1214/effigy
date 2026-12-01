import EffigyKit
import Foundation
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class CameraModel {
    enum LinkState: Equatable {
        case searching
        case connecting(String)
        case needsCode(String)
        case connected(String)
    }

    var linkState: LinkState = .searching
    var macs: [LinkClient.MacService] = []
    var message: String?
    var cameraName = "Camera"
    var colorIndex = 0
    var recordingTake: String?
    var recordingStarted: Date?
    var sending: String?
    var status = DeviceStatus(battery: -1, charging: false, thermal: 0, fps: 0, bodyTracked: false,
                              trackedJoints: 0, markerSeen: false, recording: false, paused: false)
    var lastFrame: SkeletonFrame?
    var calibrating = false
    private(set) var interfaceOrientation: UIInterfaceOrientation = .portrait

    let capture = BodyCapture()
    private let link = LinkClient()
    private let bridge: CaptureBridge
    private var statusTimer: Timer?
    private var paused = false

    init() {
        bridge = CaptureBridge(link: link)
        UIDevice.current.isBatteryMonitoringEnabled = true
        wireUpLink()
        wireUpCapture()
        link.startBrowsing()
        if DeviceInfo.bodyTrackingSupported {
            capture.run()
        } else {
            message = "This device can't track a body. Effigy Camera needs an iPhone or iPad with an A12 chip or newer."
        }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    // MARK: Link

    private func wireUpLink() {
        link.onMacsChanged = { [weak self] macs in Task { @MainActor in self?.macs = macs } }
        link.onNeedsCode = { [weak self] name in Task { @MainActor in self?.linkState = .needsCode(name) } }
        link.onConnected = { [weak self] name in
            Task { @MainActor in
                self?.linkState = .connected(name)
                self?.message = nil
                UIApplication.shared.isIdleTimerDisabled = true
            }
        }
        link.onDisconnected = { [weak self] reason in
            Task { @MainActor in
                guard let self else { return }
                if case .connected = self.linkState { self.stopRecordingLocally() }
                self.linkState = .searching
                if let reason, !reason.isEmpty { self.message = reason }
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        link.onMessage = { [weak self] msg in Task { @MainActor in self?.handle(msg) } }
    }

    func setInterfaceOrientation(_ o: UIInterfaceOrientation) {
        guard o != .unknown, o != interfaceOrientation else { return }
        interfaceOrientation = o
        capture.queue.async { [capture] in capture.interfaceOrientation = o }
    }

    func connect(_ mac: LinkClient.MacService) {
        message = nil
        linkState = .connecting(mac.name)
        link.connect(to: mac)
    }

    /// Returns false when the code doesn't match the one on the Mac.
    func submitCode(_ code: String) -> Bool {
        let ok = link.submitCode(code)
        if ok, case .needsCode(let name) = linkState { linkState = .connecting(name) }
        return ok
    }

    func disconnect() {
        link.disconnect()
        linkState = .searching
    }

    private func handle(_ msg: ControlMessage) {
        switch msg {
        case .assign(let name, let color):
            cameraName = name
            colorIndex = color
        case .startTake(let take):
            startRecording(take)
        case .stopTake:
            stopRecording()
        case .sendFiles(let take):
            sendFiles(take)
        case .setPreview(let fps, let width):
            capture.queue.async { [capture] in
                capture.previewFPS = Double(max(1, fps))
                capture.previewMaxWidth = CGFloat(width)
                capture.streamingPreview = fps > 0
            }
        case .calibrateMarker(let on):
            calibrating = on
            bridge.sendMarkers = on
        default:
            break
        }
    }

    // MARK: Capture → Mac

    private func wireUpCapture() {
        bridge.attach(to: capture)
        bridge.onLatestFrame = { [weak self] frame in Task { @MainActor in self?.lastFrame = frame } }
    }

    private func startRecording(_ take: String) {
        let name = cameraName
        guard let res = capture.session.currentFrame?.camera.imageResolution else { return }
        recordingTake = take
        recordingStarted = Date()
        let bridge = self.bridge
        capture.queue.async {
            bridge.recorder = try? Recorder(take: take, cameraName: name, width: Int(res.width), height: Int(res.height))
        }
    }

    private func stopRecording() {
        let link = self.link, bridge = self.bridge
        capture.queue.async {
            guard let rec = bridge.recorder else { return }
            bridge.recorder = nil
            rec.finish { files in link.send(.takeFinished(take: rec.take, files: files)) }
        }
        recordingTake = nil
        recordingStarted = nil
    }

    private func stopRecordingLocally() {
        let bridge = self.bridge
        capture.queue.async {
            guard let rec = bridge.recorder else { return }
            bridge.recorder = nil
            rec.finish { _ in }
        }
        recordingTake = nil
        recordingStarted = nil
    }

    private func sendFiles(_ take: String) {
        let folder = Recorder.takesFolder.appendingPathComponent(take, isDirectory: true)
        let link = self.link
        sending = take
        Task.detached { [weak self] in
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for url in files {
                guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
                let total = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                var offset: Int64 = 0
                while true {
                    while link.pendingBytes > 4_000_000 { try? await Task.sleep(for: .milliseconds(20)) }
                    guard let chunk = try? handle.read(upToCount: 256 * 1024), !chunk.isEmpty else { break }
                    let header = FileChunkHeader(take: take, file: url.lastPathComponent, offset: offset, total: total)
                    link.send(kind: .fileChunk, Wire.fileChunkPayload(header: header, bytes: chunk))
                    offset += Int64(chunk.count)
                }
                try? handle.close()
                link.send(.fileDone(take: take, file: url.lastPathComponent))
            }
            await MainActor.run { self?.sending = nil }
        }
    }

    // MARK: Status

    private func tick() {
        let f = lastFrame
        status = DeviceStatus(
            battery: UIDevice.current.batteryLevel,
            charging: UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full,
            thermal: ProcessInfo.processInfo.thermalState.rawValue,
            fps: capture.fps,
            bodyTracked: f?.bodyDetected ?? false,
            trackedJoints: f?.pose.tracked.filter { $0 }.count ?? 0,
            markerSeen: capture.markerSeen,
            recording: recordingTake != nil,
            paused: paused
        )
        if case .connected = linkState { link.send(.status(status)) }
    }

    func scenePhaseChanged(active: Bool) {
        // On iPad, Split View, Slide Over and Stage Manager can take the app off screen, which
        // pauses ARKit. Tell the Mac so it marks this camera paused instead of guessing.
        paused = !active
        if active, DeviceInfo.bodyTrackingSupported { capture.run() }
        tick()
    }
}

/// Lives on the capture queue: forwards frames to the Mac and the recorder without touching the
/// main actor.
final class CaptureBridge: @unchecked Sendable {
    let link: LinkClient
    var recorder: Recorder?            // capture queue only
    var sendMarkers = false
    var onLatestFrame: (@Sendable (SkeletonFrame) -> Void)?
    private var lastMarkerSend: TimeInterval = 0
    private var lastUIFrame: TimeInterval = 0

    init(link: LinkClient) { self.link = link }

    func attach(to capture: BodyCapture) {
        capture.onFrame = { [weak self] frame in
            guard let self else { return }
            self.link.send(kind: .skeleton, frame.encoded())
            self.recorder?.appendFrame(frame)
            // The on-device overlay only needs ~30 updates a second.
            if frame.deviceTime - self.lastUIFrame > 0.033 {
                self.lastUIFrame = frame.deviceTime
                self.onLatestFrame?(frame)
            }
        }
        capture.onPreview = { [weak self] data in
            // Drop previews rather than queue them when the network is slow; skeletons matter more.
            guard let self, self.link.pendingBytes < 300_000 else { return }
            self.link.send(kind: .preview, data)
        }
        capture.onVideo = { [weak self] buffer, t, intrinsics, orientation in
            self?.recorder?.appendVideo(buffer, time: t, intrinsics: intrinsics, orientation: orientation)
        }
        capture.onAudio = { [weak self] sample in self?.recorder?.appendAudio(sample) }
        capture.onMarker = { [weak self] m in
            guard let self, self.sendMarkers else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - self.lastMarkerSend > 0.2 else { return }
            self.lastMarkerSend = now
            self.link.send(.markerSighting(transform: floats(of: m)))
        }
    }
}
