import AVFoundation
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

    /// A short message that appears at the top of the screen and hides itself.
    struct Toast: Equatable, Identifiable {
        enum Kind { case success, info, warning, error }
        let id = UUID()
        var kind: Kind
        var text: String
    }

    var linkState: LinkState = .searching
    var macs: [LinkClient.MacService] = []
    /// Why the last connection ended or failed; shown on the Connect screen.
    var message: String?
    var toast: Toast?
    /// Camera access was turned off in Settings.
    var cameraDenied = false
    /// 0…1 while sending a take's files to the Mac.
    var sendProgress: Double?
    /// The Mac Effigy Camera reconnects to by itself when the connection drops or the app opens.
    var reconnectingTo: String?
    private var lastAttempt = Date.distantPast
    private var reconnectTask: Task<Void, Never>?
    private static let lastMacKey = "lastMac"
    private static let cameraKey = "cameraOption"
    /// "previewFill2": the default changed to showing the whole picture, so the old choice isn't carried over.
    private static let fillKey = "previewFill2"

    /// Lens / resolution / frame-rate modes body tracking supports on this device.
    let cameraOptions = BodyCapture.cameraOptions
    var cameraOptionID: String? = UserDefaults.standard.string(forKey: "cameraOption")
    /// Fill the screen (crops the edges) or fit the whole camera image (letterboxed).
    var previewFill: Bool = UserDefaults.standard.bool(forKey: "previewFill2") {
        didSet { UserDefaults.standard.set(previewFill, forKey: Self.fillKey) }
    }

    var currentCameraOption: BodyCapture.CameraOption? {
        cameraOptions.first { $0.id == cameraOptionID } ?? BodyCapture.defaultOption
    }

    /// Switches lens or mode. ARKit restarts tracking, so this device's calibration on the Mac
    /// no longer applies until it's recalibrated.
    func selectCamera(_ option: BodyCapture.CameraOption) {
        guard recordingTake == nil else {
            show(.warning, "Can't switch cameras while recording.")
            return
        }
        guard option.id != currentCameraOption?.id else { return }
        cameraOptionID = option.id
        UserDefaults.standard.set(option.id, forKey: Self.cameraKey)
        capture.run(optionID: option.id)
        show(.info, option.front
             ? "Selfie camera on. It tracks with Vision, so the skeleton is rougher and it can't see the floor marker."
             : "Switched to \(option.title). Recalibrate on the Mac before recording.")
    }
    var cameraName = "Camera"
    var colorIndex = 0
    var recordingTake: String?
    var recordingStarted: Date?
    /// Set while the Mac is being asked to start (true) or stop (false) the take from this camera.
    var recordRequest: Bool?
    private var recordRequestID = UUID()
    var sending: String?
    var status = DeviceStatus(battery: -1, charging: false, thermal: 0, fps: 0, bodyTracked: false,
                              trackedJoints: 0, markerSeen: false, recording: false, paused: false)
    var lastFrame: SkeletonFrame?
    /// The selfie camera's picture is shown mirrored; the skeleton over it follows.
    var previewMirrored = false
    var usingSelfie: Bool { currentCameraOption?.front == true }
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
        checkCameraAccess()
        // Opening the app reconnects to the Mac it was last streaming to (no code needed once paired).
        if let mac = UserDefaults.standard.string(forKey: Self.lastMacKey) { startReconnecting(to: mac) }
        capture.onFailure = { [weak self] reason in
            Task { @MainActor in self?.show(.error, reason) }
        }
        if DeviceInfo.bodyTrackingSupported {
            capture.run(optionID: cameraOptionID)
        } else {
            message = "This device can't track a body. Effigy Camera needs an iPhone or iPad with an A12 chip or newer."
        }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    // MARK: Link

    private func wireUpLink() {
        link.onMacsChanged = { [weak self] macs in
            Task { @MainActor in
                self?.macs = macs
                self?.tryReconnect()
            }
        }
        link.onNeedsCode = { [weak self] name in Task { @MainActor in self?.linkState = .needsCode(name) } }
        link.onConnected = { [weak self] name in
            Task { @MainActor in
                self?.linkState = .connected(name)
                self?.message = nil
                self?.reconnectingTo = nil
                self?.reconnectTask?.cancel()
                UserDefaults.standard.set(name, forKey: Self.lastMacKey)
                self?.show(.success, "Connected to \(name)")
                UIApplication.shared.isIdleTimerDisabled = true
            }
        }
        link.onDisconnected = { [weak self] reason in
            Task { @MainActor in
                guard let self else { return }
                if case .connected = self.linkState {
                    let wasRecording = self.recordingTake != nil
                    self.stopRecordingLocally()
                    self.message = (reason.flatMap { $0.isEmpty ? nil : $0 } ?? "Lost the connection to the Mac.")
                        + (wasRecording ? " The take was saved on this device." : "")
                } else if let reason, !reason.isEmpty {
                    self.message = reason
                }
                let wasConnected: Bool = { if case .connected = self.linkState { return true }; return false }()
                self.recordRequest = nil
                self.linkState = .searching
                self.sendProgress = nil
                // An unexpected drop: keep trying the same Mac for a while.
                if wasConnected, let mac = UserDefaults.standard.string(forKey: Self.lastMacKey) {
                    self.startReconnecting(to: mac)
                }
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
        stopReconnecting()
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

    /// The user's own disconnect: no automatic reconnect afterwards.
    func disconnect() {
        stopReconnecting()
        UserDefaults.standard.removeObject(forKey: Self.lastMacKey)
        link.disconnect()
        linkState = .searching
        message = nil
    }

    /// Tries the last Mac whenever it's visible, for up to a minute.
    func startReconnecting(to mac: String) {
        reconnectingTo = mac
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            for _ in 0..<30 {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                if case .connected = self.linkState { return }
                self.tryReconnect()
            }
            guard let self, !Task.isCancelled else { return }
            if self.reconnectingTo != nil {
                self.reconnectingTo = nil
                self.message = "Couldn't reach \(mac). Make sure Effigy is open on it, then tap it below."
            }
        }
    }

    func stopReconnecting() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectingTo = nil
    }

    private func tryReconnect() {
        guard case .searching = linkState, let name = reconnectingTo,
              let mac = macs.first(where: { $0.name == name }),
              Date().timeIntervalSince(lastAttempt) > 3 else { return }
        lastAttempt = Date()
        linkState = .connecting(name)
        link.connect(to: mac)
    }

    func show(_ kind: Toast.Kind, _ text: String) {
        let t = Toast(kind: kind, text: text)
        withAnimation(.snappy) { toast = t }
        UIAccessibility.post(notification: .announcement, argument: text)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(kind == .error ? 6 : 3.5))
            if self?.toast?.id == t.id { withAnimation(.snappy) { self?.toast = nil } }
        }
    }

    func checkCameraAccess() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted: cameraDenied = true
        default: cameraDenied = false
        }
    }

    func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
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
        case .recordRefused(let reason):
            recordRequest = nil
            show(.warning, reason)
        default:
            break
        }
    }

    // MARK: Capture → Mac

    private func wireUpCapture() {
        bridge.attach(to: capture)
        bridge.onLatestFrame = { [weak self] frame in Task { @MainActor in self?.lastFrame = frame } }
    }

    /// This camera's record button. The Mac starts and stops the take on every camera, so the
    /// button only asks; the recording state changes when the Mac's `startTake` / `stopTake` arrives.
    func toggleRecording() {
        guard case .connected = linkState, recordRequest == nil else { return }
        let start = recordingTake == nil
        let id = UUID()
        recordRequest = start
        recordRequestID = id
        link.send(.requestRecording(start: start))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.recordRequestID == id, self.recordRequest != nil else { return }
            self.recordRequest = nil
            self.show(.warning, start
                ? "The Mac didn't start recording. Update Effigy on the Mac, or press Record there."
                : "The Mac didn't stop recording. Press Stop on the Mac.")
        }
    }

    private func startRecording(_ take: String) {
        recordRequest = nil
        let name = cameraName
        guard let res = capture.session.currentFrame?.camera.imageResolution else {
            let why = "Couldn't record \(take): the camera isn't running."
            show(.error, why)
            link.send(.error(why))
            return
        }
        recordingTake = take
        recordingStarted = Date()
        let bridge = self.bridge, link = self.link
        let selfie = usingSelfie
        capture.queue.async { [weak self] in
            do {
                let recorder = try Recorder(take: take, cameraName: name, width: Int(res.width), height: Int(res.height))
                recorder.selfie = selfie
                bridge.recorder = recorder
            } catch {
                let why = "Couldn't save \(take) on this device: \(error.localizedDescription)"
                link.send(.error(why))
                Task { @MainActor in
                    self?.show(.error, why)
                    self?.recordingTake = nil
                    self?.recordingStarted = nil
                }
            }
        }
    }

    private func stopRecording() {
        recordRequest = nil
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
        sendProgress = 0
        Task.detached { [weak self] in
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            let grandTotal = max(1, files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) })
            var sent: Int64 = 0
            var lastReport = Date.distantPast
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
                    sent += Int64(chunk.count)
                    if Date().timeIntervalSince(lastReport) > 0.25 {
                        lastReport = Date()
                        let p = Double(sent) / Double(grandTotal)
                        await MainActor.run { self?.sendProgress = p }
                    }
                }
                try? handle.close()
                link.send(.fileDone(take: take, file: url.lastPathComponent))
            }
            await MainActor.run {
                self?.sending = nil
                self?.sendProgress = nil
                self?.show(.success, "Sent \(take) to the Mac")
            }
        }
    }

    // MARK: Status

    private func tick() {
        let f = lastFrame
        previewMirrored = usingSelfie && capture.previewMirrored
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
        if active { checkCameraAccess() }
        if active, DeviceInfo.bodyTrackingSupported, !cameraDenied { capture.run(optionID: cameraOptionID) }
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
        capture.onDepth = { [weak self] depth, t, lens in self?.recorder?.appendDepth(depth, time: t, videoLens: lens) }
        capture.onMarker = { [weak self] m in
            guard let self, self.sendMarkers else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - self.lastMarkerSend > 0.2 else { return }
            self.lastMarkerSend = now
            self.link.send(.markerSighting(transform: floats(of: m)))
        }
    }
}
