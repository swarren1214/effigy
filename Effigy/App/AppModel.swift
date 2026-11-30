import AppKit
import EffigyKit
import Foundation
import ImageIO
import Observation
import simd

/// What the Mac shows about one camera.
struct CameraState: Identifiable {
    var id: String
    var name: String
    var colorIndex: Int
    var placement: String
    var model: String
    var isPad: Bool
    var hasLiDAR: Bool
    var connected = true
    var status: DeviceStatus?
    var preview: CGImage?
    var lastFrame: SkeletonFrame?
    var clockUncertaintyMS: Double = .infinity
}

enum AppMode: String, CaseIterable, Identifiable {
    case live = "Live", calibrate = "Calibrate", takes = "Takes"
    var id: String { rawValue }
}

@MainActor
@Observable
final class AppModel {
    // Settings and session
    var settings = AppSettings.load()
    var session: SessionInfo
    var calibrations: [String: DeviceCalibration] = [:]
    var performer: RestSkeleton?
    var mode: AppMode = .live
    var sessions: [String] = []

    // Cameras
    var cameras: [CameraState] = []
    var pairingSheetOpen = false
    var pairingCode: String?
    var pairingDeviceName: String?
    var banner: String?

    // Live
    var live: LiveEngine.Published?

    // Recording
    var takeName = "Take_01"
    var recordingTake: String?
    var recordingStartedAt: Date?

    // Takes
    var takes: [TakeInfo] = []
    var selectedTake: String?
    var processed: ProcessedTake?
    var processing = false
    var playhead = 0
    var lastExport: String?

    let calibration = CalibrationController()

    nonisolated let engine = LiveEngine()
    private let hub: DeviceHub
    @ObservationIgnored private var recordingStartMac: Double = 0
    @ObservationIgnored private var processTask: Task<Void, Never>?

    init() {
        let s = AppSettings.load()
        let name = s.lastSession ?? SessionStore.sessions().first ?? Self.defaultSessionName()
        session = SessionStore.load(name) ?? SessionStore.createSession(named: name, performer: s.characterName)
        hub = DeviceHub(macID: AppSettings.macID, macName: Host.current().localizedName ?? "Mac")
        settings.lastSession = session.name
        settings.save()
        calibration.model = self
        loadSessionState()

        engine.onPublish = { [weak self] p in Task { @MainActor in self?.live = p } }
        engine.onCameraFrame = { [weak self] id, f in Task { @MainActor in self?.update(id) { $0.lastFrame = f } } }
        let engine = self.engine
        hub.onEvent = { [weak self] e in
            switch e {
            case .skeleton(let id, let frame, let macTime):
                engine.ingest(frame, device: id, macTime: macTime)
            case .preview(let id, let data):
                guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
                Task { @MainActor in self?.update(id) { $0.preview = img } }
            default:
                Task { @MainActor in self?.handle(e) }
            }
        }
        hub.start()
    }

    static func defaultSessionName() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return "\(f.string(from: Date())) Session"
    }

    // MARK: Sessions

    func loadSessionState() {
        sessions = SessionStore.sessions()
        calibrations = SessionStore.loadCalibration(session.name)
        performer = SessionStore.loadPerformer(session.name)
        takes = SessionStore.takes(session.name)
        takeName = nextTakeName(base: "Take")
        selectedTake = takes.first?.name
        processed = nil
        engine.configure(calibrations: calibrations, rest: performer)
    }

    func newSession(named name: String) {
        let clean = UnrealInbox.safeName(name.trimmingCharacters(in: .whitespaces))
        guard !clean.isEmpty else { return }
        session = SessionStore.load(clean) ?? SessionStore.createSession(named: clean, performer: settings.characterName)
        settings.lastSession = clean
        settings.save()
        loadSessionState()
        for cam in cameras where cam.connected { assign(cam.id) }
    }

    func openSession(_ name: String) {
        guard let s = SessionStore.load(name) else { return }
        session = s
        settings.lastSession = name
        settings.save()
        loadSessionState()
        for cam in cameras where cam.connected { assign(cam.id) }
    }

    func saveSettings() {
        settings.save()
        hub.broadcast(.setPreview(fps: settings.previewFPS, maxWidth: 640))
    }

    func setCalibrations(_ c: [String: DeviceCalibration]) {
        calibrations = c
        SessionStore.saveCalibration(c, session: session.name)
        engine.setCalibrations(c)
    }

    func setPerformer(_ r: RestSkeleton) {
        performer = r
        SessionStore.savePerformer(r, session: session.name)
        engine.setRest(r)
    }

    // MARK: Pairing

    func setPairingWindow(open: Bool) {
        pairingSheetOpen = open
        hub.pairingWindowOpen = open
        if !open { pairingCode = nil; pairingDeviceName = nil }
    }

    func forget(_ id: String) {
        hub.forget(id)
        cameras.removeAll { $0.id == id }
        session.cameras[id] = nil
        SessionStore.save(session)
    }

    func sendToCameras(_ msg: ControlMessage) { hub.broadcast(msg) }

    // MARK: Hub events

    private func handle(_ e: DeviceHub.Event) {
        switch e {
        case .pairingCode(let code, let name):
            pairingCode = code
            pairingDeviceName = name
        case .connected(let link):
            connected(link)
        case .disconnected(let id, let reason):
            update(id) { $0.connected = false; $0.preview = nil }
            engine.remove(device: id)
            if let name = cameras.first(where: { $0.id == id })?.name {
                banner = "\(name) disconnected" + (reason.map { ": \($0)" } ?? ".")
            }
        case .rejected(let reason):
            banner = reason
        case .status(let id, let s):
            let unc = hub.link(id).map { $0.clock.uncertainty * 1000 } ?? .infinity
            update(id) { $0.status = s; $0.clockUncertaintyMS = unc }
        case .marker(let id, let m):
            calibration.markerSighting(m, device: id)
        case .takeFinished(let id, let take, _):
            // Archive the phone's full-quality video and joints next to the take.
            hub.link(id)?.receiveFolder = SessionStore.takeFolder(session.name, take)
            hub.send(.sendFiles(take: take), to: id)
        case .fileReceived:
            break
        case .listenerFailed(let reason):
            banner = "Effigy can't listen for cameras: \(reason)"
        case .skeleton, .preview:
            break
        }
    }

    private func connected(_ link: DeviceLink) {
        let h = link.hello
        if let i = cameras.firstIndex(where: { $0.id == h.deviceID }) {
            cameras[i].connected = true
        } else {
            cameras.append(CameraState(id: h.deviceID, name: "", colorIndex: 0, placement: "", model: h.model,
                                       isPad: h.isPad, hasLiDAR: h.hasLiDAR))
        }
        assign(h.deviceID)
        hub.send(.setPreview(fps: settings.previewFPS, maxWidth: 640), to: h.deviceID)
        if pairingSheetOpen { setPairingWindow(open: false) }
        banner = nil
    }

    /// Gives a camera its letter and colour (kept per session) and tells the device.
    private func assign(_ id: String) {
        let a: CameraAssignment
        if let existing = session.cameras[id] {
            a = existing
        } else {
            let used = Set(session.cameras.values.map(\.colorIndex))
            let idx = (0..<26).first { !used.contains($0) } ?? 0
            let letter = String(Character(UnicodeScalar(UInt8(65 + idx))))
            let placements = ["Front", "Left", "Back", "Right"]
            a = CameraAssignment(name: "Cam \(letter)", colorIndex: idx, placement: placements[idx % 4])
            session.cameras[id] = a
            SessionStore.save(session)
        }
        update(id) {
            $0.name = a.name
            $0.colorIndex = a.colorIndex
            $0.placement = a.placement
        }
        cameras.sort { $0.colorIndex < $1.colorIndex }
        hub.send(.assign(cameraName: a.name, colorIndex: a.colorIndex), to: id)
    }

    func setPlacement(_ id: String, _ placement: String) {
        session.cameras[id]?.placement = placement
        SessionStore.save(session)
        update(id) { $0.placement = placement }
    }

    func update(_ id: String, _ change: (inout CameraState) -> Void) {
        guard let i = cameras.firstIndex(where: { $0.id == id }) else { return }
        change(&cameras[i])
    }

    var connectedCameras: [CameraState] { cameras.filter(\.connected) }

    // MARK: Recording

    func nextTakeName(base: String) -> String {
        let names = Set(takes.map(\.name))
        var n = 1
        while names.contains(String(format: "%@_%02d", base, n)) { n += 1 }
        return String(format: "%@_%02d", base, n)
    }

    func toggleRecording() {
        if recordingTake == nil { startRecording() } else { stopRecording() }
    }

    func startRecording() {
        let cams = connectedCameras
        guard !cams.isEmpty else {
            banner = "Connect a camera first."
            return
        }
        var name = UnrealInbox.safeName(takeName.trimmingCharacters(in: .whitespaces))
        if name.isEmpty { name = nextTakeName(base: "Take") }
        if takes.contains(where: { $0.name == name }) {
            let base = name.replacingOccurrences(of: #"_\d+$"#, with: "", options: .regularExpression)
            name = nextTakeName(base: base)
        }
        let folder = SessionStore.takeFolder(session.name, name)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var files: [String: URL] = [:]
        for c in cams { files[c.id] = folder.appendingPathComponent(fileStem(c) + ".live.joints") }
        engine.startRecording(files: files)
        recordingStartMac = monotonicNow()
        let info = TakeInfo(name: name, createdAt: Date(), macStartTime: recordingStartMac, devices: [])
        SessionStore.save(info, session: session.name)
        recordingTake = name
        recordingStartedAt = Date()
        hub.broadcast(.startTake(take: name))
    }

    func stopRecording() {
        guard let name = recordingTake else { return }
        hub.broadcast(.stopTake)
        recordingTake = nil
        recordingStartedAt = nil
        let cams = connectedCameras
        let devices = cams.map { c in
            TakeDevice(deviceID: c.id, cameraName: c.name, colorIndex: c.colorIndex,
                       clock: hub.link(c.id)?.clock.mapping ?? .identity,
                       files: [fileStem(c) + ".live.joints"])
        }
        let sessionName = session.name
        let startMac = recordingStartMac
        engine.stopRecording { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                var info = SessionStore.read(TakeInfo.self, SessionStore.takeFolder(sessionName, name).appendingPathComponent("take.json"))
                    ?? TakeInfo(name: name, createdAt: Date(), macStartTime: startMac, devices: [])
                info.devices = devices
                info.macStopTime = monotonicNow()
                info.status = .processing
                SessionStore.save(info, session: sessionName)
                self.takes = SessionStore.takes(sessionName)
                self.takeName = self.nextTakeName(base: name.replacingOccurrences(of: #"_\d+$"#, with: "", options: .regularExpression))
                self.selectedTake = name
                self.process(name)
            }
        }
    }

    private func fileStem(_ c: CameraState) -> String { c.name.replacingOccurrences(of: " ", with: "") }

    // MARK: Takes

    var selectedTakeInfo: TakeInfo? { takes.first { $0.name == selectedTake } }

    func select(_ take: String?) {
        selectedTake = take
        processed = nil
        playhead = 0
        if let take { process(take) }
    }

    func updateCleanup(_ settings: CleanupSettings) {
        guard var info = selectedTakeInfo else { return }
        info.cleanup = settings
        save(info)
        process(info.name, debounce: true)
    }

    func setRating(_ rating: Int) {
        guard var info = selectedTakeInfo else { return }
        info.rating = rating
        save(info)
    }

    private func save(_ info: TakeInfo) {
        SessionStore.save(info, session: session.name)
        if let i = takes.firstIndex(where: { $0.name == info.name }) { takes[i] = info }
    }

    /// Loads a take's recordings, fuses and cleans them, and solves the skeleton, off the main actor.
    func process(_ take: String, debounce: Bool = false) {
        processTask?.cancel()
        let sessionName = session.name
        let cals = calibrations
        let rest = performer
        processing = true
        processTask = Task { [weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(250)) }
            if Task.isCancelled { return }
            let folder = SessionStore.takeFolder(sessionName, take)
            guard let info = SessionStore.read(TakeInfo.self, folder.appendingPathComponent("take.json")) else {
                await MainActor.run { self?.processing = false }
                return
            }
            let result: ProcessedTake? = await Task.detached(priority: .userInitiated) {
                let tracks: [DeviceTrack] = info.devices.compactMap { d in
                    guard let file = d.files.first,
                          let frames = try? JointsFile.read(folder.appendingPathComponent(file)) else { return nil }
                    return DeviceTrack(deviceID: d.deviceID, frames: frames, clock: d.clock,
                                       calibration: cals[d.deviceID] ?? .uncalibrated(d.deviceID))
                }
                return TakeProcessor.process(tracks: tracks, settings: info.cleanup, rest: rest)
            }.value
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self else { return }
                self.processing = false
                var updated = info
                if let result {
                    updated.status = .ready
                    updated.quality = result.quality
                    updated.duration = result.duration
                } else {
                    updated.status = .failed
                    updated.note = "No body was tracked in this take."
                }
                self.save(updated)
                if self.selectedTake == take {
                    self.processed = result
                    self.playhead = min(self.playhead, max(0, (result?.frames.count ?? 1) - 1))
                }
            }
        }
    }

    func assetName(for take: String) -> String {
        "A_\(UnrealInbox.safeName(settings.characterName))_\(UnrealInbox.safeName(take))"
    }

    func sendSelectedToUnreal() {
        guard let p = processed, let take = selectedTake else { return }
        do {
            let url = try UnrealInbox.send(p, assetName: assetName(for: take), session: session.name,
                                           projectPath: settings.unrealProjectPath)
            lastExport = "Sent to \(url.deletingLastPathComponent().path). In Unreal run Effigy/import_effigy.py."
            if var info = selectedTakeInfo { info.exportedAs = url.lastPathComponent; save(info) }
        } catch {
            lastExport = error.localizedDescription
        }
    }

    func exportSelected(to url: URL, format: ExportFormat) {
        guard let p = processed, let take = selectedTake else { return }
        do {
            try Exporter.write(p, name: assetName(for: take), format: format, to: url)
            lastExport = "Saved \(url.lastPathComponent)."
        } catch {
            lastExport = error.localizedDescription
        }
    }

    func revealSessionInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([SessionStore.folder(session.name)])
    }
}
