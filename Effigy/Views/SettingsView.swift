import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Unreal") {
                LabeledContent("Project") {
                    HStack {
                        Text(model.settings.unrealProjectPath.isEmpty ? "Not chosen" : model.settings.unrealProjectPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…") { chooseProject() }
                    }
                }
                TextField("Character name", text: $model.settings.characterName)
                Text("Exports are named A_<Character>_<Take>, for example A_\(model.settings.characterName)_SwordSlash_03.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Cameras") {
                Stepper("Preview: \(model.settings.previewFPS) fps", value: $model.settings.previewFPS, in: 0...30, step: 2)
                Text("Lower preview rates leave more Wi-Fi for skeleton data. 0 turns previews off.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Files") {
                LabeledContent("Sessions", value: SessionStore.root.path)
                Button("Show in Finder") { NSWorkspace.shared.open(SessionStore.root) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .onChange(of: model.settings) { _, _ in model.saveSettings() }
    }

    private func chooseProject() {
        let panel = NSOpenPanel()
        panel.message = "Choose your Unreal project (.uproject)"
        panel.allowedContentTypes = [UTType(filenameExtension: "uproject") ?? .data]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            model.settings.unrealProjectPath = url.path
            model.saveSettings()
        }
    }
}
