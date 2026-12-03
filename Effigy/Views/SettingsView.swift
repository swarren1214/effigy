import AppKit
import EffigyKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { general }
            Tab("Unreal", systemImage: "cube") { unreal }
            Tab("Face & Audio", systemImage: "waveform") { faceAudio }
        }
        .frame(width: 600, height: 600)
        .onChange(of: model.settings) { old, new in
            let audioChanged = old.audioEnabled != new.audioEnabled || old.audioDeviceUID != new.audioDeviceUID
            model.saveSettings(restartAudio: audioChanged)
        }
    }

    private var general: some View {
        @Bindable var model = model
        return Form {
            Section("Cameras") {
                Stepper("Preview: \(model.settings.previewFPS) fps", value: $model.settings.previewFPS, in: 0...30, step: 2)
                Text("Lower preview rates leave more Wi-Fi for skeleton data. 0 turns previews off.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Final pass") {
                Toggle("Run automatically when a camera's recording arrives", isOn: $model.settings.finalPassAutomatically)
                Text("Uses each camera's full video and Apple's Vision body pose to fill joints ARKit lost. Takes a minute or two per take.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                TextField("GEM-X folder", text: $model.settings.gemxFolder)
                LabeledContent("Status", value: model.gemxInstalled ? "Ready" : "Not found in that folder")
            } header: {
                Text("GEM-X · experimental")
            } footer: {
                Text("NVIDIA GEM-X reads the body again from the shot camera's video. When it's set up here, takes get a Run GEM-X button.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Files") {
                LabeledContent("Sessions", value: SessionStore.root.path)
                Button("Show in Finder") { NSWorkspace.shared.open(SessionStore.root) }
            }
            Section("Updates") {
                Toggle("Download new versions automatically", isOn: $model.settings.autoUpdate)
                LabeledContent("Version", value: model.updater.currentVersion)
                LabeledContent("Status", value: updateStatus)
                HStack {
                    if model.updater.readyRelease != nil {
                        Button("Relaunch to Update") { model.updater.installAndRelaunch() }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Check Now") { Task { await model.updater.check(userInitiated: true) } }
                    }
                    Button("Release Notes") { model.updater.openReleasePage() }
                }
                Text("Effigy checks GitHub (swarren1214/effigy) when it opens and every few hours. Updates are only installed if they're signed by the same developer as this copy.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var updateStatus: String {
        switch model.updater.phase {
        case .idle: return "Not checked yet"
        case .checking: return "Checking…"
        case .upToDate: return "Up to date" + (model.updater.lastChecked.map { " · checked \($0.formatted(date: .omitted, time: .shortened))" } ?? "")
        case .downloading(let r): return "Downloading \(r.version)…"
        case .ready(let r): return "\(r.version) is ready to install"
        case .installing: return "Installing…"
        case .failed(let why): return why
        }
    }

    private var unreal: some View {
        @Bindable var model = model
        return Form {
            Section("Project") {
                LabeledContent("Project") {
                    HStack {
                        Text(model.settings.unrealProjectPath.isEmpty ? "Not chosen"
                             : (model.settings.unrealProjectPath as NSString).lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .help(model.settings.unrealProjectPath)
                        Button("Choose…") { chooseProject() }
                    }
                }
                if model.settings.unrealProjectPath.isEmpty {
                    StatusLine(kind: .warning, text: "Choose a project to send takes to Unreal.")
                } else if !FileManager.default.fileExists(atPath: model.settings.unrealProjectPath) {
                    StatusLine(kind: .error, text: "The project isn't at that path anymore. Choose it again.")
                }
                TextField("Character name", text: $model.settings.characterName)
                Text("Exports are named A_<Character>_<Take>, for example A_\(model.settings.characterName)_SwordSlash_03.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Import into Unreal automatically", isOn: $model.settings.autoImport)
                LabeledContent("Auto-import plugin") {
                    HStack {
                        if UnrealInbox.isAutoImportInstalled(projectPath: model.settings.unrealProjectPath) {
                            Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            Text("Not installed").foregroundStyle(.secondary)
                        }
                        Button(UnrealInbox.isAutoImportInstalled(projectPath: model.settings.unrealProjectPath) ? "Update" : "Install") {
                            model.installAutoImport()
                        }
                        .disabled(model.settings.unrealProjectPath.isEmpty)
                    }
                }
                Toggle("Retarget takes to a MetaHuman", isOn: $model.settings.retargetToMetaHuman)
                if model.settings.retargetToMetaHuman {
                    TextField("MetaHuman", text: $model.settings.metaHumanTarget,
                              prompt: Text("First MetaHuman in the project"))
                }
                Picker("Send automatically", selection: $model.settings.autoSendRating) {
                    Text("Off").tag(0)
                    Text("When rated ★★★ or more").tag(3)
                    Text("When rated ★★★★ or more").tag(4)
                    Text("When rated ★★★★★").tag(5)
                }
            } header: {
                Text("Capture to game")
            } footer: {
                Text("Auto-import adds a small editor plugin (Python, nothing to compile) that imports what Effigy and Reliquary send while Unreal is open; restart Unreal once after installing. Retargeting makes the IK Rigs and retargeter the first time, in /Game/Effigy/Retarget, then puts every take on your MetaHuman as A_…_MH. For a specific MetaHuman enter its folder, e.g. /Game/MetaHumans/Ash.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Live Link") {
                Toggle("Stream the skeleton to Unreal", isOn: $model.settings.liveLinkEnabled)
                TextField("Unreal machine", text: $model.settings.liveLinkHost)
                TextField("Port", value: $model.settings.liveLinkPort, format: .number.grouping(.never))
                TextField("Subject name", text: $model.settings.liveLinkSubject)
                Button("Install Live Link Plugin in Project") { model.installLiveLinkPlugin() }
                    .disabled(model.settings.unrealProjectPath.isEmpty)
                Text("In Unreal: Window → Live Link → + Source → Effigy. Use 127.0.0.1 when Unreal runs on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var faceAudio: some View {
        @Bindable var model = model
        return Form {
            Section("Dialogue mic") {
                Toggle("Record dialogue with every take", isOn: $model.settings.audioEnabled)
                Picker("Input", selection: $model.settings.audioDeviceUID) {
                    Text("System default").tag("")
                    ForEach(model.audioInputs) { Text($0.name).tag($0.id) }
                }
                .disabled(!model.settings.audioEnabled)
                AudioMeter(level: model.audioLevel)
                if let err = model.audioError {
                    StatusLine(kind: .error, text: err)
                }
            }
            Section("Live Link Face") {
                Toggle("Start Live Link Face recording with each take", isOn: $model.settings.faceEnabled)
                TextField("Face device IP address", text: $model.settings.faceHost)
                TextField("OSC port", value: $model.settings.facePort, format: .number.grouping(.never))
                TextField("Start command", text: $model.settings.faceStartAddress)
                TextField("Stop command", text: $model.settings.faceStopAddress)
                if model.settings.faceEnabled && model.settings.faceHost.isEmpty {
                    StatusLine(kind: .warning, text: "Enter the face device's IP address, shown in Live Link Face's OSC settings.")
                }
                if let reply = model.faceReply {
                    LabeledContent("Last reply", value: reply)
                }
                Text("Turn on the OSC server in Live Link Face's settings; it shows the IP and port. Set its timecode to NTP so the face lines up with the body. If recording doesn't start, check the command names for your app version.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func chooseProject() {
        let panel = NSOpenPanel()
        panel.message = "Choose your Unreal project (.uproject)"
        panel.allowedContentTypes = [UTType(filenameExtension: "uproject") ?? .data]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            model.settings.unrealProjectPath = url.path
        }
    }
}

/// Level meter for the dialogue mic (−60…0 dBFS), red when it clips.
struct AudioMeter: View {
    var level: AudioCapture.Level?

    var body: some View {
        let peak = level.map { Double(max(0, min(1, ($0.peakDB + 60) / 60))) } ?? 0
        let rms = level.map { Double(max(0, min(1, ($0.rmsDB + 60) / 60))) } ?? 0
        VStack(alignment: .leading, spacing: 4) {
            Gauge(value: rms) { Text("Level") }
                .gaugeStyle(.accessoryLinearCapacity)
                .tint(level?.clipping == true ? .red : (peak > 0.9 ? .orange : .green))
            Text(level.map { $0.clipping ? "Clipping — turn the input gain down" : String(format: "Peak %.0f dB", $0.peakDB) } ?? "No signal")
                .font(.caption)
                .foregroundStyle(level?.clipping == true ? .red : .secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
