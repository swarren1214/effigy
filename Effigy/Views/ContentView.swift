import EffigyKit
import SwiftUI

/// Camera colours (Cam A–D, then repeating), shared with the camera app.
enum CameraColors {
    static let all: [Color] = [Color(red: 0.30, green: 0.62, blue: 1.0), Color(red: 1.0, green: 0.62, blue: 0.04),
                               Color(red: 0.37, green: 0.88, blue: 0.48), Color(red: 0.84, green: 0.55, blue: 1.0)]
    static func color(_ i: Int) -> Color { all[((i % all.count) + all.count) % all.count] }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var showInspector = true
    @State private var newSessionName = ""
    @State private var showNewSession = false

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 300)
        } detail: {
            Group {
                switch model.mode {
                case .live: LiveWallView()
                case .calibrate: CalibrationView()
                case .takes: TakesView()
                case .library: LibraryView()
                }
            }
        }
        .overlay { NoticeStack() }
        .inspector(isPresented: $showInspector) {
            Group {
                switch model.mode {
                case .live, .calibrate: LiveInspector()
                case .takes: TakeInspector()
                case .library: LibraryInspector()
                }
            }
            .inspectorColumnWidth(min: 280, ideal: 320, max: 380)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Menu {
                    ForEach(model.sessions, id: \.self) { s in
                        Button(s) { model.openSession(s) }
                    }
                    Divider()
                    Button("New Session…") { showNewSession = true }
                    Button("Show in Finder") { model.revealSessionInFinder() }
                } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(model.session.name).font(.headline)
                        Text(sessionSubtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            ToolbarItem(placement: .principal) {
                Picker("Mode", selection: $model.mode) {
                    ForEach(AppMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            ToolbarItem(placement: .status) { ActivityIndicator() }
            // Take name and Record stand apart from the inspector toggle: each is its own
            // toolbar item, so each gets its own glass rather than sharing one container.
            ToolbarItem(placement: .primaryAction) {
                TextField("Take name", text: $model.takeName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 150)
                    .disabled(model.recordingTake != nil)
                    .help("Name for the next take. A number is added if it's already used.")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                RecordButton()
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button("Inspector", systemImage: "sidebar.trailing") { showInspector.toggle() }
                    .help(showInspector ? "Hide the inspector" : "Show the inspector")
            }
        }
        .toolbar(removing: .title)
        .sheet(isPresented: Binding(get: { model.pairingSheetOpen }, set: { model.setPairingWindow(open: $0) })) {
            AddPhoneSheet()
        }
        .alert("New Session", isPresented: $showNewSession) {
            TextField("Name", text: $newSessionName)
            Button("Create") { model.newSession(named: newSessionName); newSessionName = "" }
                .disabled(newSessionName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel", role: .cancel) { newSessionName = "" }
        } message: {
            Text("Takes, calibration and bone lengths are kept per session. Use a new session when the cameras move.")
        }
    }

    private var sessionSubtitle: String {
        let n = model.connectedCameras.count
        let calibrated = model.connectedCameras.allSatisfy { model.calibrations[$0.id]?.markerSeenAt != nil }
        return "\(n) camera\(n == 1 ? "" : "s")" + (n > 0 ? (calibrated ? " · calibrated" : " · not calibrated") : "")
    }
}

struct RecordButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button {
            model.toggleRecording()
        } label: {
            if let started = model.recordingStartedAt {
                Label {
                    Text(timerInterval: started...Date.distantFuture, countsDown: false).monospacedDigit()
                } icon: {
                    Image(systemName: "stop.fill")
                }
            } else {
                Label("Record", systemImage: "record.circle")
            }
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(.glassProminent)
        .tint(.red)
        .disabled(model.connectedCameras.isEmpty)
        .help(model.connectedCameras.isEmpty ? "Connect a camera to record"
              : model.recordingTake == nil ? "Start recording on every camera (⌘R)" : "Stop recording (⌘R)")
    }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @State private var cameraToForget: CameraState?

    var body: some View {
        List {
            Section("Cameras") {
                ForEach(model.cameras) { cam in
                    HStack(spacing: Metrics.small + 2) {
                        Circle().fill(cam.connected ? CameraColors.color(cam.colorIndex) : Color.secondary.opacity(0.4))
                            .frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(cam.name).fontWeight(.semibold)
                                .foregroundStyle(cam.connected ? .primary : .secondary)
                            Text(cam.connected ? "\(model.session.heroCameraID == cam.id ? "Hero · " : "")\(cam.placement) · \(cam.isMac ? "Mac camera" : cam.isPad ? "iPad" : "iPhone")"
                                 : "Disconnected — open Effigy Camera")
                                .font(.caption).foregroundStyle(cam.connected ? Color.secondary : Color.orange)
                        }
                        Spacer()
                        if let s = cam.status, s.battery >= 0, cam.connected {
                            Label("\(Int(s.battery * 100))%", systemImage: batterySymbol(s.battery))
                                .labelStyle(.titleAndIcon)
                                .font(.caption).monospacedDigit()
                                .foregroundStyle(s.battery < 0.2 ? Color.red : Color.secondary)
                                .help(s.battery < 0.2 ? "Battery low — plug this device in" : "Battery")
                        }
                    }
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .combine)
                    .help(cam.connected ? "" : "Open Effigy Camera on this device. It reconnects to this Mac by itself; if it doesn't, tap this Mac in its list.")
                    .contextMenu {
                        Menu("Placement") {
                            ForEach(["Front", "Left", "Back", "Right", "Face"], id: \.self) { p in
                                Button(p) { model.setPlacement(cam.id, p) }
                            }
                        }
                        if !cam.isMac {
                            if model.session.heroCameraID == cam.id {
                                Button("Use as a Witness Camera") { model.setHeroCamera(nil) }
                            } else {
                                Button("Use as the Hero Camera") { model.setHeroCamera(cam.id) }
                            }
                        }
                        Divider()
                        Button("Forget This Device…", role: .destructive) { cameraToForget = cam }
                    }
                }
                if model.cameras.isEmpty {
                    Text("No cameras paired").foregroundStyle(.secondary)
                }
                Button("Add a Phone…", systemImage: "plus") { model.setPairingWindow(open: true) }
                    .buttonStyle(.borderless)
                    .help("Pair an iPhone or iPad running Effigy Camera (⇧⌘N)")
                Menu {
                    let available = model.availableMacCameras
                    if available.isEmpty {
                        Text("No other cameras attached to this Mac")
                    }
                    ForEach(available, id: \.id) { cam in
                        Button(cam.name) { model.addMacCamera(cam.id) }
                    }
                } label: {
                    Label("Add a Mac Camera", systemImage: "web.camera")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Use a webcam or Continuity Camera as another angle. It's tracked on the Mac and counts less than a phone.")
            }
            Section("Takes") {
                ForEach(model.takes.prefix(8), id: \.name) { take in
                    Button {
                        model.mode = .takes
                        model.select(take.name)
                    } label: {
                        HStack {
                            Text(take.name)
                            Spacer()
                            Text(String(repeating: "★", count: take.rating)).foregroundStyle(.yellow)
                        }
                    }
                    .buttonStyle(.plain)
                }
                if model.takes.isEmpty {
                    Text("No takes yet").foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.sidebar)
        .confirmationDialog("Forget \(cameraToForget?.name ?? "this device")?",
                            isPresented: Binding(get: { cameraToForget != nil }, set: { if !$0 { cameraToForget = nil } }),
                            presenting: cameraToForget) { cam in
            Button("Forget", role: .destructive) { model.forget(cam.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It will need to pair again with a new code. Takes it already recorded are kept.")
        }
    }

    private func batterySymbol(_ level: Float) -> String {
        switch level {
        case ..<0.2: return "battery.0percent"
        case ..<0.5: return "battery.25percent"
        case ..<0.8: return "battery.50percent"
        default: return "battery.100percent"
        }
    }
}

struct AddPhoneSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: Metrics.content) {
            Image(systemName: "iphone.radiowaves.left.and.right")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            if let code = model.pairingCode {
                Text("Enter this code on \(model.pairingDeviceName ?? "the device")")
                    .font(.title3.bold())
                Text(code.map(String.init).joined(separator: " "))
                    .font(.system(size: 44, weight: .semibold, design: .rounded).monospacedDigit())
                    .padding(.horizontal, 24).padding(.vertical, 12)
                    .glassEffect(.regular, in: .rect(cornerRadius: 16))
                    .textSelection(.enabled)
                    .accessibilityLabel("Pairing code \(code)")
            } else {
                Text("Add a phone or iPad").font(.title3.bold())
                Text("Open Effigy Camera on the device and tap this Mac. A 6-digit code will appear here.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                ProgressView().controlSize(.small)
                Text("Not showing up? Check both are on the same Wi-Fi and that Local Network access is allowed for Effigy Camera.")
                    .font(.caption).foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            Button("Cancel") { model.setPairingWindow(open: false) }
                .keyboardShortcut(.cancelAction)
                .padding(.top, Metrics.small)
        }
        .padding(Metrics.large + 8)
        .frame(width: 420)
    }
}

/// Background work in the toolbar: processing, final passes and batch sends.
struct ActivityIndicator: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if activity == nil, let r = model.updater.readyRelease {
            Button("Update to \(r.version)", systemImage: "arrow.down.circle") { model.updater.installAndRelaunch() }
                .help("Effigy \(r.version) has downloaded. Relaunch to finish updating.")
        } else if let text = activity {
            HStack(spacing: Metrics.small) {
                ProgressView().controlSize(.small)
                Text(text).font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.horizontal, Metrics.small)
            .accessibilityElement(children: .combine)
        }
    }

    private var activity: String? {
        if let p = model.libraryProgress { return "Processing \(min(p.done + 1, p.total)) of \(p.total)…" }
        if let p = model.importProgress { return "Importing \(min(p.done + 1, p.total)) of \(p.total)…" }
        if let running = model.finalPassProgress.first {
            return "Final pass on \(running.key) — \(Int(running.value * 100))%"
        }
        if model.processing { return "Processing take…" }
        return nil
    }
}
