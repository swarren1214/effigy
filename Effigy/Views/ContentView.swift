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
            .overlay(alignment: .bottom) { bannerView }
        }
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
                .frame(width: 360)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                TextField("Take name", text: $model.takeName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 160)
                    .disabled(model.recordingTake != nil)
                RecordButton()
                Button("Inspector", systemImage: "sidebar.trailing") { showInspector.toggle() }
            }
        }
        .sheet(isPresented: Binding(get: { model.pairingSheetOpen }, set: { model.setPairingWindow(open: $0) })) {
            AddPhoneSheet()
        }
        .alert("New Session", isPresented: $showNewSession) {
            TextField("Name", text: $newSessionName)
            Button("Create") { model.newSession(named: newSessionName); newSessionName = "" }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Takes, calibration and bone lengths are kept per session.")
        }
    }

    private var sessionSubtitle: String {
        let n = model.connectedCameras.count
        let calibrated = model.connectedCameras.allSatisfy { model.calibrations[$0.id]?.markerSeenAt != nil }
        return "\(n) camera\(n == 1 ? "" : "s")" + (n > 0 ? (calibrated ? " · calibrated" : " · not calibrated") : "")
    }

    @ViewBuilder private var bannerView: some View {
        if let banner = model.banner {
            HStack {
                Text(banner)
                Button("Dismiss", systemImage: "xmark") { model.banner = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .padding(.bottom, 16)
        }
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
        .help(model.recordingTake == nil ? "Start recording on every camera (⌘R)" : "Stop recording (⌘R)")
    }
}

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            Section("Cameras") {
                ForEach(model.cameras) { cam in
                    HStack(spacing: 10) {
                        Circle().fill(CameraColors.color(cam.colorIndex)).frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(cam.name).fontWeight(.semibold)
                            Text(cam.connected ? "\(cam.placement) · \(cam.isPad ? "iPad" : "iPhone")" : "Disconnected")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let s = cam.status, s.battery >= 0 {
                            Text("\(Int(s.battery * 100))%").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .contextMenu {
                        Menu("Placement") {
                            ForEach(["Front", "Left", "Back", "Right", "Face"], id: \.self) { p in
                                Button(p) { model.setPlacement(cam.id, p) }
                            }
                        }
                        Button("Forget This Device", role: .destructive) { model.forget(cam.id) }
                    }
                }
                Button("Add a Phone…", systemImage: "plus") { model.setPairingWindow(open: true) }
                    .buttonStyle(.borderless)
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
    }
}

struct AddPhoneSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 18) {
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
            }
            Button("Cancel") { model.setPairingWindow(open: false) }
                .keyboardShortcut(.cancelAction)
        }
        .padding(32)
        .frame(width: 420)
    }
}
