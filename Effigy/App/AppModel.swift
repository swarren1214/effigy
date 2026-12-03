import AppKit
import AVFoundation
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
    /// A camera attached to this Mac (webcam), tracked with Vision here.
    var isMac = false
}

enum AppMode: String, CaseIterable, Identifiable {
    case live = "Live", calibrate = "Calibrate", takes = "Takes", library = "Library"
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

    /// Successes, warnings and errors shown at the bottom right (see Feedback.swift).
    var notices: [Notice] = []

    // Live
    var live: LiveEngine.Published?

    // Recording
    var takeName = "Take_01"
    var recordingTake: String?
    var recordingStartedAt: Date?

    // Library (every session's takes)
    var library: [LibraryEntry] = []
    var librarySelection: Set<LibraryEntry.ID> = []
    var libraryProgress: (done: Int, total: Int)?
    /// Animation files imported from other tools (see ImportedClips.swift).
    var clips: [ImportedClip] = []
    var importProgress: (done: Int, total: Int)?
    /// The single selected library item, solved for the preview, and where its playhead is.
    var libraryPreview: ProcessedTake?
    var libraryPreviewItemID: String?
    var libraryPreviewLoading = false
    var libraryPlayhead = 0
    @ObservationIgnored var libraryPreviewKey: String?
    @ObservationIgnored var libraryPreviewTask: Task<Void, Never>?
    /// Imported clips' motion, read once per clip.
    @ObservationIgnored var clipMotions: [String: ImportedMotion] = [:]

    // Accuracy of the selected take (Phase A)
    var accuracy: AccuracyReport?
    var refiningCalibration = false

    // Take preview
    var previewLayers = PreviewLayers()
    var previewCameraID: String?

    // Takes
    var takes: [TakeInfo] = []
    var selectedTake: String?
    var processed: ProcessedTake?
    var processing = false
    var playhead = 0

    // Phase 3: audio, Live Link Face, Live Link
    var audioLevel: AudioCapture.Level?
    var audioInputs: [AudioCapture.InputDevice] = []
    var audioError: String?
    var faceReply: String?

    // Phase 4: final pass per take (0…1 while running)
    var finalPassProgress: [String: Double] = [:]
    /// 0…1 and the current step while GEM-X reads a take.
    var gemxProgress: [String: Double] = [:]
    var gemxStage: [String: String] = [:]
    /// The selected take's depth sensor check, one per camera that saved depth.
    var depthReports: [DepthReport] = []

    let calibration = CalibrationController()
    /// Updates from GitHub Releases (Updater.swift).
    let updater = Updater()

    nonisolated let engine = LiveEngine()
    private let hub: DeviceHub
    @ObservationIgnored private var recordingStartMac: Double = 0
    @ObservationIgnored private var processTask: Task<Void, Never>?
    @ObservationIgnored private let audio = AudioCapture()
    @ObservationIgnored private let face = FaceDeviceController()
    /// Cameras attached to this Mac, by camera ID.
    @ObservationIgnored private var macSources: [String: MacCameraSource] = [:]
    /// Files each device still owes for a take ("take|device" → file names).
    @ObservationIgnored private var pendingFiles: [String: Set<String>] = [:]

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

        // Reopen the Mac cameras used last time.
        for device in MacCameraSource.available() where settings.macCameraIDs.contains(MacCameraSource.idFor(device)) {
            attachMacCamera(device, announce: false)
        }

        audio.onLevel = { [weak self] l in Task { @MainActor in self?.audioLevel = l } }
        face.onReply = { [weak self] r in Task { @MainActor in self?.faceReply = r } }
        audioInputs = AudioCapture.inputDevices()
        applySettings(restartAudio: true)
        updater.start(model: self)
    }

    /// Pushes settings out to the audio input, Live Link stream and face device.
    func applySettings(restartAudio: Bool = false) {
        engine.configureLiveLink(enabled: settings.liveLinkEnabled, host: settings.liveLinkHost,
                                 port: settings.liveLinkPort, subject: settings.liveLinkSubject)
        face.configure(host: settings.faceEnabled ? settings.faceHost : "", port: UInt16(clamping: settings.facePort))
        if restartAudio {
            if settings.audioEnabled {
                audio.start(deviceUID: settings.audioDeviceUID)
            } else {
                audio.stop()
                audioLevel = nil
            }
            audioError = audio.lastError
        }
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
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let clean = UnrealInbox.safeName(trimmed)
        let existed = SessionStore.load(clean) != nil
        session = SessionStore.load(clean) ?? SessionStore.createSession(named: clean, performer: settings.characterName)
        settings.lastSession = clean
        settings.save()
        loadSessionState()
        for cam in cameras where cam.connected { assign(cam.id) }
        notify(existed ? .info : .success, existed ? "Opened \(clean)" : "Created \(clean)",
               existed ? "A session with that name already existed, so it was opened." : "Calibrate before recording: cameras are lined up per session.")
    }

    func openSession(_ name: String) {
        guard let s = SessionStore.load(name) else {
            notify(.error, "Couldn't open \(name)", "Its session.json is missing or unreadable.")
            return
        }
        session = s
        settings.lastSession = name
        settings.save()
        loadSessionState()
        for cam in cameras where cam.connected { assign(cam.id) }
    }

    func saveSettings(restartAudio: Bool = false) {
        settings.save()
        hub.broadcast(.setPreview(fps: settings.previewFPS, maxWidth: 640))
        applySettings(restartAudio: restartAudio)
    }

    /// Installs the HearthInbox plugin so Unreal imports (and retargets) takes on its own.
    func installAutoImport() {
        do {
            let isNew = try UnrealInbox.installAutoImport(projectPath: settings.unrealProjectPath)
            if isNew {
                notify(.success, "Auto-import installed", "Restart Unreal once to load it. After that, takes you send are imported while the editor is open.")
            } else {
                notify(.success, "Auto-import is up to date")
            }
        } catch {
            notify(.error, "Couldn't install auto-import", error.localizedDescription, action: .openSettings)
        }
    }

    /// Before a send: keep the auto-import plugin installed and current. Returns a note when the
    /// editor needs a restart to pick it up.
    func prepareAutoImport() -> String? {
        guard settings.autoImport, !settings.unrealProjectPath.isEmpty else { return nil }
        guard let isNew = try? UnrealInbox.installAutoImport(projectPath: settings.unrealProjectPath) else { return nil }
        return isNew ? "Installed auto-import in the project; restart Unreal once and it will import this take." : nil
    }

    func installLiveLinkPlugin() {
        do {
            let url = try UnrealPlugin.install(projectPath: settings.unrealProjectPath)
            notify(.success, "Live Link plugin installed",
                   "Reopen the project in Unreal and let it rebuild, then add the Effigy source in Window → Live Link.",
                   action: .showInFinder(url))
        } catch {
            notify(.error, "Couldn't install the Live Link plugin", error.localizedDescription, action: .openSettings)
        }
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

    // MARK: Mac cameras (Phase G)

    /// Cameras attached to this Mac that aren't in use yet.
    var availableMacCameras: [(id: String, name: String)] {
        MacCameraSource.available().map { (MacCameraSource.idFor($0), $0.localizedName) }
            .filter { item in !cameras.contains { $0.id == item.id && $0.connected } }
    }

    func addMacCamera(_ id: String) {
        guard let device = MacCameraSource.available().first(where: { MacCameraSource.idFor($0) == id }) else {
            notify(.error, "That camera isn't available", "Check it's plugged in, or that Continuity Camera is nearby and unlocked.")
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                Task { @MainActor [weak self] in
                    if ok { self?.attachMacCamera(device, announce: true) } else { self?.cameraAccessDenied() }
                }
            }
        case .authorized:
            attachMacCamera(device, announce: true)
        default:
            cameraAccessDenied()
        }
    }

    func isPlaced(_ id: String) -> Bool {
        let c = calibrations[id]
        return c?.markerSeenAt != nil || c?.reprojectionPX != nil
    }

    private func cameraAccessDenied() {
        notify(.error, "Camera access is off for Effigy", "Turn it on in System Settings → Privacy & Security → Camera.")
    }

    private func attachMacCamera(_ device: AVCaptureDevice, announce: Bool) {
        guard let source = MacCameraSource(device: device) else {
            notify(.error, "Couldn't open \(device.localizedName)", "Another app may be using it.")
            return
        }
        let id = source.id
        macSources[id]?.stop()
        macSources[id] = source
        let engine = self.engine
        source.onFrame = { frame in engine.ingest(frame, device: id, macTime: frame.deviceTime) }
        source.onPreview = { [weak self] img in Task { @MainActor in self?.update(id) { $0.preview = img } } }
        source.onStatus = { [weak self] s in Task { @MainActor in self?.update(id) { $0.status = s; $0.clockUncertaintyMS = 0 } } }
        if let i = cameras.firstIndex(where: { $0.id == id }) {
            cameras[i].connected = true
        } else {
            cameras.append(CameraState(id: id, name: "", colorIndex: 0, placement: "", model: device.localizedName,
                                       isPad: false, hasLiDAR: false, isMac: true))
        }
        assign(id)
        // Until a take places it in the room, a Mac camera only shows its own view.
        engine.setTrust(device: id, isPlaced(id) ? 0.5 : 0)
        source.start()
        if !settings.macCameraIDs.contains(id) {
            settings.macCameraIDs.append(id)
            settings.save()
        }
        if announce {
            let name = cameras.first { $0.id == id }?.name ?? "Camera"
            notify(.success, "\(name) added: \(device.localizedName)",
                   "To place it in the room, record a take with your phones, run the final pass, then Refine Calibration From This Take.")
        }
    }

    func forget(_ id: String) {
        if let source = macSources.removeValue(forKey: id) {
            source.stop()
            settings.macCameraIDs.removeAll { $0 == id }
            settings.save()
            cameras.removeAll { $0.id == id }
            engine.remove(device: id)
            notify(.info, "Mac camera removed")
            return
        }
        let name = cameras.first { $0.id == id }?.name ?? "The device"
        defer { notify(.info, "\(name) forgotten", "Pair it again from Add a Phone to use it.") }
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
                let during = recordingTake != nil
                notify(during ? .error : .warning, "\(name) disconnected",
                       (reason.map { "\($0). " } ?? "") + (during
                        ? "It keeps recording on the device; its files arrive when it reconnects."
                        : "It reconnects by itself when Effigy Camera is open on the same Wi-Fi."))
            }
        case .rejected(let reason):
            notify(.warning, "A device couldn't connect", reason)
        case .status(let id, let s):
            let unc = hub.link(id).map { $0.clock.uncertainty * 1000 } ?? .infinity
            update(id) { $0.status = s; $0.clockUncertaintyMS = unc }
        case .marker(let id, let m):
            calibration.markerSighting(m, device: id)
        case .takeFinished(let id, let take, let files):
            // Archive the phone's full-quality video and joints next to the take.
            hub.link(id)?.receiveFolder = SessionStore.takeFolder(session.name, take)
            pendingFiles["\(take)|\(id)"] = Set(files.map(\.file))
            hub.send(.sendFiles(take: take), to: id)
        case .fileReceived(let id, let take, let file):
            let key = "\(take)|\(id)"
            pendingFiles[key]?.remove(file)
            if pendingFiles[key]?.isEmpty == true {
                pendingFiles[key] = nil
                let stillWaiting = pendingFiles.keys.contains { $0.hasPrefix(take + "|") }
                if !stillWaiting {
                    if settings.finalPassAutomatically {
                        runFinalPass(take)
                    } else {
                        notify(.success, "All recordings received for \(take)", "Run the final pass from the take's inspector for the best result.",
                               action: .openTake(take))
                    }
                }
            }
        case .listenerFailed(let reason):
            notify(.error, "Effigy can't listen for cameras", reason + " Check that Local Network access is on for Effigy in System Settings → Privacy & Security.")
        case .deviceError(let id, let text):
            let name = cameras.first { $0.id == id }?.name ?? "A camera"
            notify(.error, "\(name) reported a problem", text)
        case .recordRequest(let id, let start):
            recordRequest(from: id, start: start)
        case .skeleton, .preview:
            break
        }
    }

    /// A camera's record button. The Mac starts or stops the take for every camera, exactly as
    /// its own Record button does, and tells the asking camera when it can't.
    private func recordRequest(from id: String, start: Bool) {
        let name = cameras.first { $0.id == id }?.name ?? "A camera"
        if start {
            if let current = recordingTake {
                hub.send(.recordRefused(reason: "The Mac is already recording \(current)."), to: id)
                return
            }
            startRecording(startedBy: name)
            if recordingTake == nil {
                hub.send(.recordRefused(reason: "The Mac couldn't start recording. Check Effigy on the Mac."), to: id)
            }
        } else {
            guard recordingTake != nil else {
                hub.send(.recordRefused(reason: "The Mac isn't recording."), to: id)
                return
            }
            stopRecording()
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
        let wasPairing = pairingSheetOpen
        if pairingSheetOpen { setPairingWindow(open: false) }
        let name = cameras.first { $0.id == h.deviceID }?.name ?? "Camera"
        notify(.success, wasPairing ? "\(name) paired" : "\(name) connected", h.name)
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

    /// `startedBy` names the camera whose record button started the take, when one did.
    func startRecording(startedBy: String? = nil) {
        let cams = connectedCameras
        guard !cams.isEmpty else {
            notify(.warning, "No cameras connected", "Connect at least one camera before recording.", action: .addPhone)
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
        var info = TakeInfo(name: name, createdAt: Date(), macStartTime: recordingStartMac, devices: [])
        info.wallClockStart = Date()
        if let hero = session.heroCameraID, cams.contains(where: { $0.id == hero }) { info.shotCameraID = hero }
        if settings.audioEnabled, audio.running {
            audio.beginFile(folder.appendingPathComponent("Dialogue.wav"))
            info.audioFile = "Dialogue.wav"
        }
        if settings.faceEnabled, face.isConfigured {
            let (slate, number) = Self.slateAndTake(name)
            face.send(settings.faceStartAddress, [.string(slate), .int(Int32(number))])
            info.faceSlate = slate
            info.faceTake = number
        }
        SessionStore.save(info, session: session.name)
        recordingTake = name
        recordingStartedAt = Date()
        hub.broadcast(.startTake(take: name))
        for c in cams where c.isMac { macSources[c.id]?.startRecording(folder: folder, stem: fileStem(c)) }
        var notes: [String] = []
        if calibrations.isEmpty && cams.count > 1 { notes.append("Cameras aren't calibrated, so they can't be combined well.") }
        if settings.audioEnabled && !audio.running { notes.append("The dialogue mic isn't running.") }
        if notes.isEmpty {
            notify(.info, "Recording \(name)", (startedBy.map { "Started from \($0). " } ?? "")
                   + "\(cams.count) camera\(cams.count == 1 ? "" : "s")" + (info.audioFile != nil ? " and dialogue." : "."))
        } else {
            notify(.warning, "Recording \(name)", (startedBy.map { "Started from \($0). " } ?? "") + notes.joined(separator: " "), action: .openSettings)
        }
    }

    func stopRecording() {
        guard let name = recordingTake else { return }
        hub.broadcast(.stopTake)
        let audioStart = audio.finishFile()
        if settings.faceEnabled, face.isConfigured { face.send(settings.faceStopAddress) }
        recordingTake = nil
        recordingStartedAt = nil
        let cams = connectedCameras
        let devices = cams.map { c in
            TakeDevice(deviceID: c.id, cameraName: c.name, colorIndex: c.colorIndex,
                       clock: hub.link(c.id)?.clock.mapping ?? .identity,
                       files: [fileStem(c) + ".live.joints"] + (c.isMac ? [fileStem(c) + ".mov", fileStem(c) + ".camera.json"] : []))
        }
        // Mac cameras' video is already here; with no phones in the take nothing else will
        // arrive, so start the final pass once their files are closed.
        let macOnly = !cams.contains { !$0.isMac }
        let finishing = cams.filter(\.isMac).compactMap { macSources[$0.id] }
        let auto = settings.finalPassAutomatically
        for (k, s) in finishing.enumerated() {
            s.stopRecording { [weak self] in
                guard macOnly, auto, k == finishing.count - 1 else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1))
                    self?.runFinalPass(name)
                }
            }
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
                info.audioStartMac = audioStart
                if audioStart == nil { info.audioFile = nil }
                info.status = .processing
                SessionStore.save(info, session: sessionName)
                self.takes = SessionStore.takes(sessionName)
                self.takeName = self.nextTakeName(base: name.replacingOccurrences(of: #"_\d+$"#, with: "", options: .regularExpression))
                self.selectedTake = name
                self.process(name)
                self.notify(.success, "Saved \(name)", "Processing now. Full-quality video arrives from each camera in the background.",
                            action: .openTake(name))
            }
        }
    }

    private func fileStem(_ c: CameraState) -> String { c.name.replacingOccurrences(of: " ", with: "") }

    /// "SwordSlash_03" → ("SwordSlash", 3) for Live Link Face's slate and take.
    static func slateAndTake(_ name: String) -> (String, Int) {
        if let r = name.range(of: #"_(\d+)$"#, options: .regularExpression), let n = Int(name[r].dropFirst()) {
            return (String(name[..<r.lowerBound]), n)
        }
        return (name, 1)
    }

    /// The best recording of one device in a take: the final-pass file, then the phone's own
    /// file, then what the Mac recorded live.
    /// With `gemx` switched on for this device, GEM-X's reading of its video comes first.
    nonisolated static func bestJoints(in folder: URL, device: TakeDevice, gemx: GemXReport? = nil) -> URL? {
        let stem = device.cameraName.replacingOccurrences(of: " ", with: "")
        let fm = FileManager.default
        let first = gemx?.use == true && gemx?.cameraID == device.deviceID ? ["\(stem).gemx.joints"] : []
        for name in first + ["\(stem).final.joints", "\(stem).joints"] + device.files {
            let url = folder.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// The take's chosen shot camera, lined up with a processed take, and its video when the
    /// take wants the plate sent. Nil when the take has none chosen or its files are missing.
    nonisolated static func shotCamera(folder: URL, info: TakeInfo, calibrations: [String: DeviceCalibration],
                                       take: ProcessedTake) -> (camera: ShotCamera, plate: URL?)? {
        guard let id = info.shotCameraID, let d = info.devices.first(where: { $0.deviceID == id }),
              !isMacCamera(id) else { return nil }
        let stem = d.cameraName.replacingOccurrences(of: " ", with: "")
        guard let ci = CameraInfo.read(folder.appendingPathComponent("\(stem).camera.json")),
              let url = bestJoints(in: folder, device: d), let frames = try? JointsFile.read(url),
              let camera = ShotCamera.build(name: d.cameraName, path: CameraPath(frames: frames), info: ci, clock: d.clock,
                                            calibration: calibrations[id] ?? .uncalibrated(id), take: take) else { return nil }
        let video = folder.appendingPathComponent("\(stem).mov")
        let wantPlate = info.shotPlate != false && FileManager.default.fileExists(atPath: video.path)
        return (camera, wantPlate ? video : nil)
    }

    /// Cameras of a take that can be sent as its shot camera (a phone with lens data).
    nonisolated static func shotCameraChoices(folder: URL, info: TakeInfo) -> [TakeDevice] {
        info.devices.filter { d in
            let stem = d.cameraName.replacingOccurrences(of: " ", with: "")
            return !isMacCamera(d.deviceID)
                && FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(stem).camera.json").path)
        }
    }

    func setShotCamera(_ id: String?) {
        guard var info = selectedTakeInfo else { return }
        info.shotCameraID = id
        save(info)
        process(info.name, debounce: true)      // the hero camera weighs more and gets a match check
    }

    /// Makes a camera the session's hero (the one filming the shot), or clears it with nil.
    /// Takes recorded from now on use it as their shot camera.
    func setHeroCamera(_ id: String?) {
        session.heroCameraID = id
        SessionStore.save(session)
        if let id, let cam = cameras.first(where: { $0.id == id }) {
            notify(.success, "\(cam.name) is the hero camera",
                   "New takes send its movement and lens to Unreal. Other cameras are witnesses.")
        }
    }

    // MARK: GEM-X (One-to-One Shot Plan, S3)

    var gemxInstalled: Bool { GemXPass.isInstalled(settings.gemxFolder) }

    /// Reads the shot camera's video again with GEM-X, then solves the take from that reading
    /// so its shot match can be compared with the one from the phone's own tracking.
    func runGemXPass(_ take: String) {
        guard gemxProgress[take] == nil else { return }
        let folder = SessionStore.takeFolder(session.name, take)
        guard let info = SessionStore.read(TakeInfo.self, folder.appendingPathComponent("take.json")) else {
            notify(.error, "Couldn't find \(take)", "Its take.json is missing from the session folder.")
            return
        }
        guard gemxInstalled else {
            notify(.warning, "GEM-X isn't set up", "Effigy looks for it in \(settings.gemxFolder). Change the folder in Settings.", action: .openSettings)
            return
        }
        let fm = FileManager.default
        func files(_ d: TakeDevice) -> (video: URL, joints: URL, info: CameraInfo)? {
            let stem = d.cameraName.replacingOccurrences(of: " ", with: "")
            let video = folder.appendingPathComponent("\(stem).mov"), joints = folder.appendingPathComponent("\(stem).joints")
            guard !Self.isMacCamera(d.deviceID), fm.fileExists(atPath: video.path), fm.fileExists(atPath: joints.path),
                  let ci = CameraInfo.read(folder.appendingPathComponent("\(stem).camera.json")) else { return nil }
            return (video, joints, ci)
        }
        // The shot camera when the take has one; otherwise the first phone whose video is here.
        let ordered = info.devices.filter { $0.deviceID == info.shotCameraID } + info.devices.filter { $0.deviceID != info.shotCameraID }
        guard let device = ordered.first(where: { files($0) != nil }), let f = files(device) else {
            notify(.warning, "Nothing for GEM-X to read in \(take)",
                   "It needs a phone's full video, which arrives after the take. Mac cameras aren't supported yet.")
            return
        }
        let before = info.gemx?.use == true ? nil : AccuracyReport.read(folder.appendingPathComponent("accuracy.json"))?.hero
        let stem = device.cameraName.replacingOccurrences(of: " ", with: "")
        gemxProgress[take] = 0
        gemxStage[take] = "Starting GEM-X"
        let gemxFolder = settings.gemxFolder
        Task { [weak self] in
            do {
                let r = try await GemXPass.run(video: f.video, joints: f.joints, info: f.info,
                                               output: folder.appendingPathComponent("\(stem).gemx.joints"), folder: gemxFolder) { p, stage in
                    Task { @MainActor in
                        guard self?.gemxProgress[take] != nil else { return }
                        self?.gemxProgress[take] = p
                        if !stage.isEmpty { self?.gemxStage[take] = stage }
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    self.gemxProgress[take] = nil
                    self.gemxStage[take] = nil
                    var updated = SessionStore.read(TakeInfo.self, folder.appendingPathComponent("take.json")) ?? info
                    let earlier = updated.gemx
                    updated.gemx = GemXReport(cameraID: device.deviceID, frames: r.frames, seconds: r.seconds, use: true,
                                              matchBeforePX: before.map(\.medianPX) ?? earlier?.matchBeforePX,
                                              worstBeforePX: before.map(\.worstPX) ?? earlier?.worstBeforePX)
                    self.save(updated)
                    self.notify(.success, "GEM-X read \(take)",
                                "\(r.frames) frames from \(device.cameraName) in \(Int(r.seconds.rounded())) s. Solving the take from it now.",
                                action: .openTake(take))
                    self.process(take)
                }
            } catch {
                await MainActor.run {
                    self?.gemxProgress[take] = nil
                    self?.gemxStage[take] = nil
                    self?.notify(.error, "GEM-X couldn't read \(take)", error.localizedDescription)
                }
            }
        }
    }

    /// Switches the selected take between GEM-X's reading and the phone's own tracking.
    func setUseGemX(_ on: Bool) {
        guard var info = selectedTakeInfo, info.gemx != nil, info.gemx?.use != on else { return }
        info.gemx?.use = on
        save(info)
        process(info.name)
    }

    /// How the MetaHuman follows the performer for a take: the take's own choice, or positions
    /// when a camera goes with it (the shot was framed on the performer) and the pose otherwise.
    nonisolated static func retargetMode(_ info: TakeInfo?, withCamera: Bool) -> ContactGoals.Mode {
        info?.retargetMode.flatMap(ContactGoals.Mode.init(rawValue:)) ?? (withCamera ? .positions : .pose)
    }

    func setRetargetMode(_ mode: ContactGoals.Mode) {
        guard var info = selectedTakeInfo else { return }
        info.retargetMode = mode.rawValue
        save(info)
    }

    func setShotPlate(_ on: Bool) {
        guard var info = selectedTakeInfo else { return }
        info.shotPlate = on
        save(info)
    }

    /// Reads a take's recordings (best available per camera, plus final-pass hands) and
    /// processes them. Safe off the main actor; used by Takes and the Library.
    nonisolated static func load(folder: URL, info: TakeInfo, calibrations: [String: DeviceCalibration],
                                 rest: RestSkeleton?) -> ProcessedTake? {
        var tracks: [DeviceTrack] = []
        var views: [CameraTrack] = []
        var names: [String: String] = [:]
        for d in info.devices {
            guard let url = bestJoints(in: folder, device: d, gemx: info.gemx), let frames = try? JointsFile.read(url) else { continue }
            let stem = d.cameraName.replacingOccurrences(of: " ", with: "")
            // GEM-X reads the body 30 times a second; the camera's own movement stays at full rate.
            let cameraFrames = url.lastPathComponent.hasSuffix(".gemx.joints")
                ? (bestJoints(in: folder, device: d).flatMap { try? JointsFile.read($0) } ?? frames) : frames
            let cal = calibrations[d.deviceID] ?? .uncalibrated(d.deviceID)
            // The hero camera films the shot, so where cameras disagree the solve leans its way.
            // A selfie camera tracks with Vision, like a Mac camera: rougher than ARKit, unless
            // GEM-X has read its video since.
            let info0 = CameraInfo.read(folder.appendingPathComponent("\(stem).camera.json"))
            let rough = isMacCamera(d.deviceID) || (info0?.tracker == "vision" && !url.lastPathComponent.hasSuffix(".gemx.joints"))
            let trust: Float = d.deviceID == info.shotCameraID && !isMacCamera(d.deviceID) ? 2 : (rough ? 0.5 : 1)
            // A Mac camera that hasn't been placed in the room yet can't be combined with the others.
            if isMacCamera(d.deviceID), cal.markerSeenAt == nil, cal.reprojectionPX == nil, info.devices.count > 1 { continue }
            names[d.deviceID] = d.cameraName
            tracks.append(DeviceTrack(deviceID: d.deviceID, frames: frames, clock: d.clock, calibration: cal,
                                      hands: HandsFile.read(folder.appendingPathComponent("\(stem).hands.json")), trust: trust))
            // Multi-camera solving needs the camera's lens and its 2D points from the final pass.
            if let ci = CameraInfo.read(folder.appendingPathComponent("\(stem).camera.json")),
               let kp = try? KeypointsFile.read(folder.appendingPathComponent("\(stem).keypoints")), !kp.isEmpty,
               cal.markerSeenAt != nil || cal.reprojectionPX != nil || info.devices.count == 1 {
                let path = isMacCamera(d.deviceID) ? CameraPath.fixed : CameraPath(frames: cameraFrames)
                views.append(CameraTrack(deviceID: d.deviceID, lens: CameraLens(info: ci, calibration: cal), clock: d.clock,
                                         path: path, calibration: cal, keypoints: kp, trust: trust))
            }
        }
        var result = TakeProcessor.process(tracks: tracks, settings: info.cleanup, rest: rest, handPoses: info.handPoses ?? [],
                                           multiView: views, cameraNames: names)
        // The match check: the solve drawn through the hero camera against its own video.
        if let id = info.shotCameraID, let take = result {
            let hero = views.first { $0.deviceID == id } ?? heroView(folder: folder, info: info, id: id, calibrations: calibrations)
            if let hero { result?.accuracy?.hero = HeroCheck.measure(take: take, camera: hero, name: names[id] ?? hero.deviceID) }
        }
        return result
    }

    /// What each camera's depth sensor saw of the performer in a take (selfie cameras save one).
    nonisolated static func depthReports(folder: URL, info: TakeInfo) -> [DepthReport] {
        info.devices.compactMap { d in
            let stem = d.cameraName.replacingOccurrences(of: " ", with: "")
            guard let file = try? DepthFile.read(folder.appendingPathComponent("\(stem).depth")), !file.frames.isEmpty,
                  let url = bestJoints(in: folder, device: d, gemx: info.gemx), let track = try? JointsFile.read(url) else { return nil }
            return DepthCheck.measure(name: d.cameraName, lens: file.lens, depth: file.frames, track: track)
        }
    }

    /// The hero camera's lens, path and 2D points, when it wasn't already part of the solve
    /// (an uncalibrated hero among several cameras is still worth checking against itself).
    nonisolated static func heroView(folder: URL, info: TakeInfo, id: String, calibrations: [String: DeviceCalibration]) -> CameraTrack? {
        guard !isMacCamera(id), let d = info.devices.first(where: { $0.deviceID == id }) else { return nil }
        let stem = d.cameraName.replacingOccurrences(of: " ", with: "")
        let cal = calibrations[id] ?? .uncalibrated(id)
        guard let url = bestJoints(in: folder, device: d), let frames = try? JointsFile.read(url),
              let ci = CameraInfo.read(folder.appendingPathComponent("\(stem).camera.json")),
              let kp = try? KeypointsFile.read(folder.appendingPathComponent("\(stem).keypoints")), !kp.isEmpty else { return nil }
        return CameraTrack(deviceID: id, lens: CameraLens(info: ci, calibration: cal), clock: d.clock,
                           path: CameraPath(frames: frames), calibration: cal, keypoints: kp)
    }

    /// Mac cameras (webcams) are tracked with Vision on the Mac rather than ARKit on a phone.
    nonisolated static func isMacCamera(_ id: String) -> Bool { id.hasPrefix("mac-") }

    /// Every camera's multi-view inputs for a take, for calibration refinement.
    nonisolated static func cameraTracks(folder: URL, info: TakeInfo, calibrations: [String: DeviceCalibration],
                                         includeUncalibrated: Bool) -> [CameraTrack] {
        info.devices.compactMap { d in
            let stem = d.cameraName.replacingOccurrences(of: " ", with: "")
            let cal = calibrations[d.deviceID] ?? .uncalibrated(d.deviceID)
            guard includeUncalibrated || cal.markerSeenAt != nil || cal.reprojectionPX != nil,
                  let url = bestJoints(in: folder, device: d), let frames = try? JointsFile.read(url),
                  let ci = CameraInfo.read(folder.appendingPathComponent("\(stem).camera.json")),
                  let kp = try? KeypointsFile.read(folder.appendingPathComponent("\(stem).keypoints")), !kp.isEmpty else { return nil }
            return CameraTrack(deviceID: d.deviceID, lens: CameraLens(info: ci, calibration: cal), clock: d.clock,
                               path: isMacCamera(d.deviceID) ? .fixed : CameraPath(frames: frames),
                               calibration: cal, keypoints: kp, trust: isMacCamera(d.deviceID) ? 0.5 : 1)
        }
    }

    // MARK: Final pass (Phase 4)

    /// Runs Vision's 3D body pose over each camera's full recording to fill joints ARKit lost,
    /// then reprocesses the take.
    func runFinalPass(_ take: String) {
        guard finalPassProgress[take] == nil else { return }
        let folder = SessionStore.takeFolder(session.name, take)
        guard let info = SessionStore.read(TakeInfo.self, folder.appendingPathComponent("take.json")) else {
            notify(.error, "Couldn't find \(take)", "Its take.json is missing from the session folder.")
            return
        }
        finalPassProgress[take] = 0
        let devices = info.devices
        Task { [weak self] in
            var checked = 0, improved = 0, filled = 0, handFrames = 0, missing: [String] = []
            for (k, d) in devices.enumerated() {
                let stem = d.cameraName.replacingOccurrences(of: " ", with: "")
                let video = folder.appendingPathComponent("\(stem).mov")
                let phone = folder.appendingPathComponent("\(stem).joints")
                let source = FileManager.default.fileExists(atPath: phone.path) ? phone
                    : folder.appendingPathComponent(d.files.first ?? "")
                guard FileManager.default.fileExists(atPath: video.path), FileManager.default.fileExists(atPath: source.path) else {
                    missing.append(d.cameraName)
                    continue
                }
                let count = Double(devices.count)
                do {
                    let r = try await VisionPass.run(video: video, joints: source,
                                                     output: folder.appendingPathComponent("\(stem).final.joints"),
                                                     handsOutput: folder.appendingPathComponent("\(stem).hands.json"),
                                                     cameraInfo: CameraInfo.read(folder.appendingPathComponent("\(stem).camera.json")),
                                                     keypointsOutput: folder.appendingPathComponent("\(stem).keypoints")) { p in
                        Task { @MainActor in self?.finalPassProgress[take] = (Double(k) + p) / count }
                    }
                    checked += r.framesChecked; improved += r.framesImproved; filled += r.jointsFilled
                    handFrames += r.handFrames
                } catch {
                    missing.append("\(d.cameraName) (\(error.localizedDescription))")
                }
            }
            var note = checked == 0 ? "ARKit tracked every joint; nothing to fill."
                : "Filled \(filled) joints in \(improved) of \(checked) frames where ARKit lost track."
            note += handFrames == 0 ? " No hands found, so fingers stay relaxed."
                : " Read finger curls from \(handFrames) frames."
            if !missing.isEmpty { note += " Skipped: \(missing.joined(separator: ", "))." }
            let finalNote = note
            let allSkipped = missing.count == devices.count
            await MainActor.run {
                guard let self else { return }
                self.finalPassProgress[take] = nil
                var updated = SessionStore.read(TakeInfo.self, folder.appendingPathComponent("take.json")) ?? info
                updated.finalPassDone = !allSkipped
                updated.finalPassNote = finalNote
                self.save(updated)
                if self.selectedTake == take { self.process(take) }
                if allSkipped {
                    self.notify(.error, "Final pass couldn't run on \(take)",
                                "No camera's full recording is here yet. " + finalNote, action: .runFinalPass(take))
                } else if !missing.isEmpty {
                    self.notify(.warning, "Final pass finished for \(take), with gaps", finalNote, action: .openTake(take))
                } else {
                    self.notify(.success, "Final pass finished for \(take)", finalNote, action: .openTake(take))
                }
            }
        }
    }

    // MARK: Takes

    var selectedTakeInfo: TakeInfo? { takes.first { $0.name == selectedTake } }

    func select(_ take: String?) {
        selectedTake = take
        processed = nil
        playhead = 0
        depthReports = []
        accuracy = take.flatMap { AccuracyReport.read(SessionStore.takeFolder(session.name, $0).appendingPathComponent("accuracy.json")) }
        if let take { process(take) }
    }

    // MARK: Accuracy (Phase A) and calibration from a take (Phase D)

    /// Compares the selected take with a reference capture (BVH) of the same performance.
    func compareWithReference(_ url: URL) {
        guard let take = selectedTake, let p = processed else { return }
        let folder = SessionStore.takeFolder(session.name, take)
        Task { [weak self] in
            let result: Result<ReferenceComparison, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let motion = try ReferenceImport.read(url)
                    guard let c = ReferenceImport.compare(motion, source: url.lastPathComponent, poses: p.poses, fps: p.fps) else {
                        throw ReferenceImport.ImportError.tooFewJoints
                    }
                    return .success(c)
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self else { return }
            switch result {
            case .success(let c):
                var acc = self.accuracy ?? p.accuracy ?? AccuracyReport(method: "fused", cameras: 0, reprojectionPX: nil, cameraPX: [:], jointPX: [:],
                                                                        boneSteadinessCM: 0, footSlideCMPerSecond: 0, measuredShare: 0, markerTouchCM: nil)
                acc.reference = c
                try? acc.write(to: folder.appendingPathComponent("accuracy.json"))
                self.accuracy = acc
                self.notify(c.meanErrorCM <= AccuracyReport.Target.referenceCM ? .success : .warning,
                            String(format: "%.1f cm from the reference", c.meanErrorCM),
                            String(format: "Average joint error over %d frames, lined up with a %.2f s offset.", c.framesCompared, c.timeOffset))
            case .failure(let e):
                self.notify(.error, "Couldn't compare with \(url.lastPathComponent)", e.localizedDescription)
            }
        }
    }

    /// Uses the performer in a take to refine every camera's calibration: position, tilt, focal
    /// length and lens distortion. Uncalibrated Mac webcams are placed from scratch.
    func refineCalibration(fromTake take: String) {
        guard !refiningCalibration else { return }
        let folder = SessionStore.takeFolder(session.name, take)
        guard let info = SessionStore.read(TakeInfo.self, folder.appendingPathComponent("take.json")),
              let start = processedStart(info) else { return }
        refiningCalibration = true
        let cals = calibrations
        let fixedID = info.devices.first { cals[$0.deviceID]?.markerSeenAt != nil }?.deviceID
        Task { [weak self] in
            let outcome: (updated: [String: DeviceCalibration], lines: [String], placed: [String])? = await Task.detached(priority: .userInitiated) {
                let fps = 30.0
                let duration = (info.macStopTime ?? info.macStartTime) - info.macStartTime
                let count = max(1, Int(duration * fps))
                let all = AppModel.cameraTracks(folder: folder, info: info, calibrations: cals, includeUncalibrated: true)
                let calibrated = all.filter { $0.calibration.markerSeenAt != nil || $0.calibration.reprojectionPX != nil }
                guard calibrated.count >= 2 else { return nil }
                let refined = BundleAdjust.refine(calibrated, start: start, fps: fps, count: count, fixed: fixedID)
                var updated: [String: DeviceCalibration] = [:]
                var lines: [String] = []
                let names = Dictionary(uniqueKeysWithValues: info.devices.map { ($0.deviceID, $0.cameraName) })
                for (tr, r) in zip(refined.tracks, refined.results) {
                    var cal = tr.calibration
                    cal.reprojectionPX = r.afterPX.isNaN ? nil : r.afterPX
                    updated[tr.deviceID] = cal
                    lines.append(String(format: "%@ %.1f → %.1f px", names[tr.deviceID] ?? tr.deviceID, r.beforePX, r.afterPX))
                }
                // Place cameras that have never been calibrated (Mac webcams) against the others.
                var placed: [String] = []
                let frames = MultiView.triangulate(refined.tracks, start: start, fps: fps, count: count)
                let pts = TakeSolver.solve(frames).points
                for tr in all where tr.calibration.markerSeenAt == nil && tr.calibration.reprojectionPX == nil {
                    guard let placement = BundleAdjust.place(tr, points: pts, start: start, fps: fps) else { continue }
                    let err = placement.1
                    var cal = placement.0.calibration
                    cal.reprojectionPX = err
                    cal.markerSeenAt = Date()
                    updated[tr.deviceID] = cal
                    placed.append(String(format: "%@ placed (%.1f px)", names[tr.deviceID] ?? tr.deviceID, err))
                }
                return (updated, lines, placed)
            }.value
            guard let self else { return }
            self.refiningCalibration = false
            guard let outcome else {
                self.notify(.warning, "Couldn't refine calibration from \(take)",
                            "It needs two or more calibrated cameras with the final pass done (their 2D points).", action: .runFinalPass(take))
                return
            }
            var all = self.calibrations
            for (k, v) in outcome.updated { all[k] = v }
            self.setCalibrations(all)
            for id in self.macSources.keys where self.isPlaced(id) { self.engine.setTrust(device: id, 0.5) }
            self.notify(.success, "Calibration refined from \(take)", (outcome.lines + outcome.placed).joined(separator: "\n"))
            if self.selectedTake == take { self.process(take) }
        }
    }

    /// Mac-clock start of a take's processed frame 0 (the earliest recording), for refinement.
    private func processedStart(_ info: TakeInfo) -> Double? {
        if let p = processed, selectedTake == info.name { return p.startMacTime }
        return info.macStartTime
    }

    // MARK: Hand poses

    /// Adds a weapon grip on both hands for one second from the playhead.
    func addHandPose() {
        guard var info = selectedTakeInfo else { return }
        let fps = processed?.fps ?? 60
        let start = Double(playhead) / fps
        let end = min(start + 1, processed?.duration ?? start + 1)
        info.handPoses = (info.handPoses ?? []) + [HandPoseRegion(start: start, end: max(end, start + 0.2))]
        save(info)
        process(info.name, debounce: true)
    }

    func updateHandPose(_ region: HandPoseRegion) {
        guard var info = selectedTakeInfo, let i = info.handPoses?.firstIndex(where: { $0.id == region.id }) else { return }
        var r = region
        if r.end < r.start { swap(&r.start, &r.end) }
        info.handPoses?[i] = r
        save(info)
        process(info.name, debounce: true)
    }

    func removeHandPose(_ id: UUID) {
        guard var info = selectedTakeInfo else { return }
        info.handPoses?.removeAll { $0.id == id }
        save(info)
        process(info.name, debounce: true)
    }

    var playheadSeconds: Double { Double(playhead) / (processed?.fps ?? 60) }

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
        if shouldAutoSend(info) { sendSelectedToUnreal() }
    }

    /// Rated at or above the auto-send threshold, processed, and not sent yet.
    func shouldAutoSend(_ info: TakeInfo) -> Bool {
        settings.autoSendRating > 0 && info.rating >= settings.autoSendRating && info.status == .ready
            && info.exportedAs == nil && !settings.unrealProjectPath.isEmpty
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
            let (result, depth): (ProcessedTake?, [DepthReport]) = await Task.detached(priority: .userInitiated) {
                (AppModel.load(folder: folder, info: info, calibrations: cals, rest: rest),
                 AppModel.depthReports(folder: folder, info: info))
            }.value
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self else { return }
                self.processing = false
                if self.selectedTake == take { self.depthReports = depth }
                var updated = info
                if let result {
                    updated.status = .ready
                    updated.quality = result.quality
                    updated.duration = result.duration
                    if var acc = result.accuracy {
                        acc.reference = AccuracyReport.read(folder.appendingPathComponent("accuracy.json"))?.reference
                        try? acc.write(to: folder.appendingPathComponent("accuracy.json"))
                        if self.selectedTake == take { self.accuracy = acc }
                    }
                } else {
                    updated.status = .failed
                    updated.note = info.devices.isEmpty
                        ? "No camera recordings were saved with this take."
                        : "No body was tracked in this take. Check that the performer was in view of at least one camera."
                    if info.status != .failed {
                        self.notify(.error, "Couldn't solve \(take)", updated.note, action: .reprocess(take))
                    }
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
            let info = selectedTakeInfo
            var extras = UnrealInbox.Extras(faceSlate: info?.faceSlate, faceTake: info?.faceTake,
                                            wallClockStart: info?.wallClockStart, retargetTo: settings.retargetSpec)
            let restartNote = prepareAutoImport()
            if let file = info?.audioFile, let start = info?.audioStartMac {
                extras.audio = SessionStore.takeFolder(session.name, take).appendingPathComponent(file)
                extras.audioOffset = start - p.startMacTime
            }
            var cameraNote = ""
            if let info, info.shotCameraID != nil {
                if let shot = Self.shotCamera(folder: SessionStore.takeFolder(session.name, take), info: info,
                                              calibrations: calibrations, take: p) {
                    extras.camera = shot.camera
                    extras.plate = shot.plate
                    cameraNote = " with \(shot.camera.cameraName)'s camera move"
                } else {
                    notify(.warning, "Sent without the camera",
                           "The chosen camera's recording doesn't cover this take, or its files haven't arrived yet.")
                }
            }
            if settings.retargetToMetaHuman, Self.retargetMode(info, withCamera: extras.camera != nil) == .positions {
                extras.contacts = ContactGoals.build(take: p, mode: .positions)
            }
            let url = try UnrealInbox.send(p, assetName: assetName(for: take), session: session.name,
                                           projectPath: settings.unrealProjectPath, extras: extras)
            if let restartNote {
                notify(.warning, "Sent \(take) — restart Unreal", restartNote)
            } else if settings.autoImport {
                notify(.success, "Sent \(take) to Unreal\(cameraNote)",
                       "It's imported while the editor is open" + (settings.retargetToMetaHuman ? " and retargeted to your MetaHuman." : "."))
            } else {
                notify(.success, "Sent \(take) to the Unreal inbox", "In Unreal run Inbox/import_inbox.py.",
                       action: .showInFinder(url))
            }
            if var info = selectedTakeInfo { info.exportedAs = url.lastPathComponent; save(info) }
        } catch {
            notify(.error, "Couldn't send \(take) to Unreal", error.localizedDescription,
                   action: settings.unrealProjectPath.isEmpty ? .openSettings : nil)
        }
    }

    func exportSelected(to url: URL, format: ExportFormat) {
        guard let p = processed, let take = selectedTake else { return }
        do {
            try Exporter.write(p, name: assetName(for: take), format: format, to: url)
            notify(.success, "Exported \(url.lastPathComponent)", nil, action: .showInFinder(url))
        } catch {
            notify(.error, "Couldn't export \(take)", error.localizedDescription)
        }
    }

    func revealSessionInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([SessionStore.folder(session.name)])
    }
}
