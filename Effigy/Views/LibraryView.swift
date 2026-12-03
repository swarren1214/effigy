import AppKit
import EffigyKit
import SwiftUI
import UniformTypeIdentifiers

/// Every take from every session, plus animations imported from other tools, in one table:
/// find them, rate them, preview one, and send or export many at once.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var minRating = 0
    @State private var groupFilter = ""
    @State private var sortOrder = [KeyPathComparator(\LibraryRow.created, order: .reverse)]
    @State private var clipsToDelete: [ImportedClip] = []
    @State private var dropTargeted = false

    var body: some View {
        VSplitView {
            table
                .frame(minHeight: 150, idealHeight: 260)
            LibraryPreview()
                .frame(minHeight: 240, idealHeight: 380)
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search takes, animations, sessions, performers")
        .dropDestination(for: URL.self) { urls, _ in
            model.importAnimations(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: Metrics.panelRadius)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .overlay { Label("Drop to import animations", systemImage: "square.and.arrow.down").font(.title3).chip() }
                    .padding(Metrics.small)
                    .allowsHitTesting(false)
            }
        }
        .onAppear { model.reloadLibrary() }
        .onChange(of: model.librarySelection) { model.refreshLibraryPreview() }
        .confirmationDialog(clipsToDelete.count == 1 ? "Move “\(clipsToDelete[0].name)” to the Trash?"
                                                     : "Move \(clipsToDelete.count) animations to the Trash?",
                            isPresented: Binding(get: { !clipsToDelete.isEmpty }, set: { if !$0 { clipsToDelete = [] } })) {
            Button("Move to Trash", role: .destructive) { model.deleteClips(clipsToDelete); clipsToDelete = [] }
            Button("Cancel", role: .cancel) { clipsToDelete = [] }
        } message: {
            Text("The imported copy and its edits go to the Trash. The file you imported from isn't touched.")
        }
    }

    private var table: some View {
        @Bindable var model = model
        return Table(of: LibraryRow.self, selection: $model.librarySelection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \LibraryRow.name) { (r: LibraryRow) in
                HStack(spacing: Metrics.small) {
                    Image(systemName: r.isClip ? "figure.walk.motion" : "film")
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                        .help(r.isClip ? "Imported animation" : "Captured take")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(r.name).fontWeight(.medium)
                        if let detail = r.detail { Text(detail).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
            }
            TableColumn("Session", value: \LibraryRow.group) { (r: LibraryRow) in Text(r.group) }
            TableColumn("Performer", value: \LibraryRow.performer) { (r: LibraryRow) in
                Text(r.performer.isEmpty ? "—" : r.performer).foregroundStyle(r.performer.isEmpty ? Color.secondary : Color.primary)
            }
            TableColumn("Added", value: \LibraryRow.created) { (r: LibraryRow) in
                Text(r.created.formatted(date: .abbreviated, time: .shortened))
            }
            TableColumn("Length", value: \LibraryRow.duration) { (r: LibraryRow) in
                Text(r.lengthText).monospacedDigit()
            }
            .width(60)
            TableColumn("Rating", value: \LibraryRow.rating) { (r: LibraryRow) in
                StarRating(rating: r.rating) { model.setRating($0, for: r.item) }
            }
            .width(90)
            TableColumn("Source", value: \LibraryRow.source) { (r: LibraryRow) in
                Text(r.source).foregroundStyle(.secondary)
            }
            .width(80)
            TableColumn("Sent as", value: \LibraryRow.exported) { (r: LibraryRow) in
                Text(r.exported.isEmpty ? "—" : r.exported)
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        } rows: {
            ForEach(rows) { r in TableRow(r) }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            let items = model.libraryItems.filter { ids.contains($0.id) }
            if items.count == 1, let e = items.first?.entry {
                Button("Open in Takes") { model.open(e) }
            }
            Button("Send to Unreal") { model.sendToUnreal(items) }
                .disabled(model.libraryProgress != nil || model.settings.unrealProjectPath.isEmpty)
            Button(items.count == 1 && items.first?.clip != nil ? "Show Original in Finder" : "Show in Finder") {
                model.revealInFinder(items)
            }
            let clips = items.compactMap(\.clip)
            if !clips.isEmpty {
                Divider()
                Button(clips.count == 1 ? "Move Animation to Trash…" : "Move \(clips.count) Animations to Trash…", role: .destructive) {
                    clipsToDelete = clips
                }
            }
        } primaryAction: { ids in
            if let id = ids.first, let e = model.library.first(where: { $0.id == id }) { model.open(e) }
        }
        .onDeleteCommand {
            let clips = model.selectedLibraryItems.compactMap(\.clip)
            if !clips.isEmpty { clipsToDelete = clips }
        }
        .safeAreaInset(edge: .top) { filterBar }
        .overlay {
            if model.libraryItems.isEmpty {
                ContentUnavailableView {
                    Label("Nothing in the library yet", systemImage: "film.stack")
                } description: {
                    Text("Takes you record in any session show up here. You can also import animations from other tools — BVH, glTF, FBX, USD — or drop the files here.")
                } actions: {
                    Button("Import Animations…") { chooseFiles() }
                }
            } else if rows.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
    }

    private var filterBar: some View {
        HStack(spacing: 12) {
            Picker("Session", selection: $groupFilter) {
                Text("Everything").tag("")
                let groups = Set(model.libraryItems.map(\.group))
                ForEach(groups.filter { $0 != LibraryItem.importedGroup }.sorted(), id: \.self) { Text($0).tag($0) }
                if groups.contains(LibraryItem.importedGroup) {
                    Divider()
                    Text("Imported animations").tag(LibraryItem.importedGroup)
                }
            }
            .fixedSize()
            Picker("Rating", selection: $minRating) {
                Text("Any rating").tag(0)
                ForEach(1...5, id: \.self) { n in Text(String(repeating: "★", count: n) + (n < 5 ? " or more" : "")).tag(n) }
            }
            .fixedSize()
            Spacer()
            Text("\(rows.count) of \(model.libraryItems.count)").font(.callout).foregroundStyle(.secondary)
            Button("Import Animations…", systemImage: "square.and.arrow.down") { chooseFiles() }
                .disabled(model.importProgress != nil)
                .help("Bring in animation files from other tools: BVH, glTF (.glb), and FBX, USD or DAE when Blender is installed. You can also drop files on the library.")
            Button("Refresh", systemImage: "arrow.clockwise") { model.reloadLibrary() }
                .labelStyle(.iconOnly)
                .help("Reload the library from disk")
        }
        .padding(.horizontal, Metrics.medium).padding(.vertical, Metrics.small)
        .background(.bar)
    }

    private var rows: [LibraryRow] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return model.libraryItems
            .filter { $0.rating >= minRating }
            .filter { groupFilter.isEmpty || $0.group == groupFilter }
            .filter { item in
                q.isEmpty || [item.name, item.group, item.performer, item.clip?.sourceFile ?? ""]
                    .contains { $0.lowercased().contains(q) }
            }
            .map(LibraryRow.init)
            .sorted(using: sortOrder)
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.message = "Choose animation files to import (BVH, glTF, FBX, USD, DAE)"
        panel.prompt = "Import"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = ClipImporter.supportedExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK { model.importAnimations(panel.urls) }
    }
}

/// Flat, sortable values for the table.
struct LibraryRow: Identifiable {
    let item: LibraryItem
    var id: String { item.id }
    var name: String { item.name }
    var group: String { item.group }
    var performer: String { item.performer }
    var created: Date { item.created }
    var duration: Double { item.duration ?? 0 }
    var rating: Int { item.rating }
    var source: String { item.source }
    var exported: String { item.exportedAs ?? "" }
    var isClip: Bool { item.clip != nil }
    var detail: String? {
        switch item {
        case .take(let e): return e.take.finalPassDone == true ? "Final pass" : nil
        case .clip(let c): return c.edits.isDefault ? nil : ClipEditor.summary(c.edits)
        }
    }
    var lengthText: String {
        guard duration > 0 else { return "—" }
        if duration < 10 { return String(format: "%.1f s", duration) }
        let t = Int(duration.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

struct StarRating: View {
    var rating: Int
    var set: (Int) -> Void

    var body: some View {
        HStack(spacing: 1) {
            ForEach(1...5, id: \.self) { n in
                Image(systemName: n <= rating ? "star.fill" : "star")
                    .foregroundStyle(n <= rating ? AnyShapeStyle(.yellow) : AnyShapeStyle(.tertiary))
                    .onTapGesture { set(n == rating ? 0 : n) }
            }
        }
        .font(.caption)
        .accessibilityElement()
        .accessibilityLabel("\(rating) of 5 stars")
        .accessibilityAdjustableAction { dir in
            switch dir {
            case .increment: set(min(5, rating + 1))
            case .decrement: set(max(0, rating - 1))
            @unknown default: break
            }
        }
    }
}

// MARK: - Preview

/// The selected item on the mannequin (or your preview character), with play, scrub and loop.
/// Imported clips show their edits live.
struct LibraryPreview: View {
    @Environment(AppModel.self) private var model
    @State private var playing = false
    @State private var loop = true
    @State private var timer: Timer?
    @State private var layers = PreviewLayers(video: false, skeleton: false, character: true)

    var body: some View {
        let items = model.selectedLibraryItems
        ZStack {
            Color(white: 0.08)
            if items.count == 1, let p = model.libraryPreview {
                SceneStage(frame: p.frames[safe: min(model.libraryPlayhead, p.frames.count - 1)], rest: p.rest,
                           layers: layers, lens: nil, characterPath: model.settings.previewCharacterPath,
                           characterError: { model.notify(.warning, "Couldn't use that character", $0, action: nil) })
                    .overlay(alignment: .topLeading) { layerBar }
                    .overlay(alignment: .topTrailing) {
                        if model.libraryPreviewLoading { ProgressView().controlSize(.small).padding(Metrics.medium) }
                    }
                    .overlay(alignment: .bottom) { transport(p).padding(.bottom, Metrics.content) }
            } else if items.count == 1, model.libraryPreviewLoading {
                ProgressView(items.first?.clip != nil ? "Preparing preview…" : "Processing take…")
            } else if items.count == 1 {
                ContentUnavailableView("Can't preview this", systemImage: "exclamationmark.triangle",
                                       description: Text("No body could be solved from it."))
            } else {
                ContentUnavailableView(items.isEmpty ? "Nothing selected" : "\(items.count) items selected",
                                       systemImage: "figure.walk.motion",
                                       description: Text("Select one take or animation to preview it here."))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Metrics.panelRadius))
        .padding(Metrics.small)
        .onChange(of: model.libraryPreviewItemID) {
            stop()
            if model.libraryPreviewItemID != nil { play() }   // selecting something starts it looping
        }
        .onAppear { if model.libraryPreview != nil { play() } }
        .onDisappear { stop() }
    }

    private var layerBar: some View {
        HStack(spacing: 10) {
            Toggle("Skeleton", systemImage: "figure.stand", isOn: $layers.skeleton)
            Toggle("Character", systemImage: "person.fill", isOn: $layers.character)
            if layers.character { CharacterMenu() }
        }
        .toggleStyle(.button)
        .controlSize(.small)
        .chip()
        .padding(Metrics.medium)
    }

    private func transport(_ p: ProcessedTake) -> some View {
        let last = max(1, p.frames.count - 1)
        return HStack(spacing: 8) {
            Button("Previous frame", systemImage: "chevron.left") { step(-1, p) }
            Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") { playing ? stop() : play() }
                .keyboardShortcut(.space, modifiers: [])
            Button("Next frame", systemImage: "chevron.right") { step(1, p) }
            Slider(value: Binding(get: { Double(min(model.libraryPlayhead, last)) },
                                  set: { stop(); model.libraryPlayhead = Int($0.rounded()) }),
                   in: 0...Double(last))
                .frame(minWidth: 160, maxWidth: 360)
                .accessibilityLabel("Playhead")
            Text(String(format: "%.2f / %.2f s", Double(model.libraryPlayhead) / p.fps, Double(last) / p.fps))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Toggle("Loop", systemImage: "repeat", isOn: $loop)
                .toggleStyle(.button)
                .help("Play the animation over and over")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
    }

    private func step(_ d: Int, _ p: ProcessedTake) {
        stop()
        model.libraryPlayhead = max(0, min(p.frames.count - 1, model.libraryPlayhead + d))
    }

    /// Reads the preview fresh every tick, so edits made while it plays show straight away.
    private func play() {
        guard let p = model.libraryPreview else { return }
        playing = true
        if model.libraryPlayhead >= p.frames.count - 1 { model.libraryPlayhead = 0 }
        let start = Date(), from = model.libraryPlayhead
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 60, repeats: true) { _ in
            Task { @MainActor in
                guard let p = model.libraryPreview, p.frames.count > 1 else { stop(); return }
                let i = from + Int(Date().timeIntervalSince(start) * p.fps)
                if i < p.frames.count {
                    model.libraryPlayhead = i
                } else if loop {
                    model.libraryPlayhead = i % p.frames.count
                } else {
                    stop()
                    model.libraryPlayhead = p.frames.count - 1
                }
            }
        }
    }

    private func stop() {
        playing = false
        timer?.invalidate()
        timer = nil
    }
}

// MARK: - Inspector

/// The selected imported clip's edits, then batch actions for the whole selection.
struct LibraryInspector: View {
    @Environment(AppModel.self) private var model
    @State private var format: ExportFormat = .glb

    var body: some View {
        let items = model.selectedLibraryItems
        Form {
            if items.count == 1, let clip = items.first?.clip {
                ClipEditor(clip: clip)
            }
            Section {
                if items.isEmpty {
                    Text("Select takes or animations to send or export them together. ⌘-click or ⇧-click to pick several.")
                        .foregroundStyle(.secondary)
                } else {
                    LabeledContent("Selected", value: "\(items.count) item\(items.count == 1 ? "" : "s")")
                    let total = Int(items.compactMap(\.duration).reduce(0, +).rounded())
                    LabeledContent("Total length", value: String(format: "%d:%02d", total / 60, total % 60))
                    let groups = Set(items.map(\.group))
                    LabeledContent("Sessions", value: groups.count == 1 ? groups.first! : "\(groups.count)")
                    let noFinal = items.compactMap(\.entry).filter { $0.take.finalPassDone != true }.count
                    if noFinal > 0 {
                        Label("\(noFinal) take\(noFinal == 1 ? "" : "s") without the final pass: fingers stay relaxed and lost joints aren't filled.",
                              systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Unreal") {
                Button("Send to Unreal", systemImage: "paperplane") { model.sendToUnreal(items) }
                    .disabled(items.isEmpty || model.libraryProgress != nil || model.settings.unrealProjectPath.isEmpty)
                if model.settings.unrealProjectPath.isEmpty {
                    StatusLine(kind: .warning, text: "Choose your Unreal project in Settings to send takes.")
                }
                Text("Takes are processed with their own session's calibration and performer; imported animations with their edits. Each lands in the project's Inbox (imported ones in Effigy/Imported).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Export files") {
                Picker("Format", selection: $format) {
                    Text("glTF (.glb)").tag(ExportFormat.glb)
                    Text("BVH").tag(ExportFormat.bvh)
                }
                Button("Export…", systemImage: "square.and.arrow.up") { chooseFolder(items) }
                    .disabled(items.isEmpty || model.libraryProgress != nil)
            }
            if let p = model.libraryProgress {
                Section {
                    ProgressView(value: Double(p.done), total: Double(max(1, p.total))) {
                        Text("Processing \(min(p.done + 1, p.total)) of \(p.total)…")
                    }
                }
            }
            if let p = model.importProgress {
                Section {
                    ProgressView(value: Double(p.done), total: Double(max(1, p.total))) {
                        Text("Importing \(min(p.done + 1, p.total)) of \(p.total)…")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func chooseFolder(_ items: [LibraryItem]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        if panel.runModal() == .OK, let url = panel.url {
            model.export(items, to: url, format: format)
        }
    }
}

/// Name, speed, trim, direction and mirroring for one imported clip. Changes are saved as you
/// make them and the preview follows; the imported file itself never changes.
struct ClipEditor: View {
    @Environment(AppModel.self) private var model
    var clip: ImportedClip

    /// The latest copy (the one passed in can be a frame behind while a slider drags).
    private var current: ImportedClip { model.clips.first { $0.id == clip.id } ?? clip }

    var body: some View {
        let c = current
        let r = c.edits.range(sourceDuration: c.sourceDuration)
        Section("Animation") {
            TextField("Name", text: Binding(get: { current.name }, set: { var x = current; x.name = $0; model.updateClip(x, refresh: false) }))
            LabeledContent("Source", value: "\(c.format) · \(c.sourceFile)")
            LabeledContent("Original", value: String(format: "%.2f s at %g fps", c.sourceDuration, c.sourceFPS))
            LabeledContent("Bones matched", value: "\(c.report.matchedBones) of \(c.report.sourceJoints)")
            Group {
                if !c.report.hasFingers {
                    Text("No finger bones in the file, so the hands stay relaxed.")
                }
                let estimated = c.report.estimated.filter { $0 != "eyes" }
                if !estimated.isEmpty {
                    Text("Estimated from nearby bones: \(estimated.joined(separator: ", ")).")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        Section("Speed") {
            HStack {
                Slider(value: Binding(get: { log2(current.edits.clampedSpeed) },
                                      set: { v in edit { $0.speed = (pow(2, v) * 100).rounded() / 100 } }),
                       in: log2(ClipEdits.speedRange.lowerBound)...log2(ClipEdits.speedRange.upperBound))
                    .accessibilityLabel("Speed")
                    .accessibilityValue(String(format: "%.2f times", c.edits.speed))
                Text(String(format: "%.2f×", c.edits.speed)).monospacedDigit().frame(width: 52, alignment: .trailing)
            }
            HStack(spacing: 4) {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { s in
                    Button(s == 1 ? "1×" : String(format: "%g×", s)) { edit { $0.speed = s } }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(abs(c.edits.speed - s) < 0.001 ? Color.accentColor : nil)
                }
            }
            LabeledContent("Length", value: String(format: "%.2f s", c.duration))
        }
        Section("Trim") {
            trimRow("In", value: Binding(get: { r.lowerBound },
                                         set: { v in edit { $0.trimStart = min(v, ($0.trimEnd ?? c.sourceDuration) - 1 / c.sourceFPS) } }),
                    atPlayhead: { t in edit { $0.trimStart = min(t, ($0.trimEnd ?? c.sourceDuration) - 1 / c.sourceFPS) } })
            trimRow("Out", value: Binding(get: { r.upperBound },
                                          set: { v in edit { $0.trimEnd = v >= c.sourceDuration - 0.0005 ? nil : max(v, $0.trimStart + 1 / c.sourceFPS) } }),
                    atPlayhead: { t in edit { $0.trimEnd = max(t, $0.trimStart + 1 / c.sourceFPS) } })
            Text("In and Out are times in the original. Set them by dragging, or play to a moment and click the pin.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("Motion") {
            Toggle("Reverse", isOn: editBinding(\.reverse))
            Toggle("Mirror (swap left and right)", isOn: editBinding(\.mirror))
            Toggle("In place", isOn: editBinding(\.inPlace))
                .help("Remove travel across the floor; turning and up-and-down motion stay. Good for walk and run cycles.")
            Toggle("Root motion", isOn: editBinding(\.rootMotion))
                .help("Move the root bone with the body, as captured takes do. Off: the pelvis carries all the movement.")
            Button("Reset Changes", systemImage: "arrow.uturn.backward") { edit { $0 = ClipEdits() } }
                .disabled(c.edits.isDefault)
        }
    }

    private func trimRow(_ label: String, value: Binding<Double>, atPlayhead: @escaping (Double) -> Void) -> some View {
        let c = current
        return HStack {
            Text(label).frame(width: 30, alignment: .leading)
            Slider(value: value, in: 0...max(c.sourceDuration, 0.001))
                .accessibilityLabel("\(label) point")
            Text(String(format: "%.2f s", value.wrappedValue)).monospacedDigit().frame(width: 56, alignment: .trailing)
            Button("Set \(label) at Playhead", systemImage: "pin") {
                guard model.libraryPreviewItemID == LibraryItem.clip(c).id, let p = model.libraryPreview else { return }
                atPlayhead(c.edits.sourceTime(output: Double(model.libraryPlayhead) / p.fps, sourceDuration: c.sourceDuration))
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Set the \(label) point to where the preview is")
        }
    }

    private func edit(_ change: (inout ClipEdits) -> Void) {
        var x = current
        change(&x.edits)
        guard x.edits != current.edits else { return }
        model.updateClip(x)
    }

    private func editBinding(_ kp: WritableKeyPath<ClipEdits, Bool>) -> Binding<Bool> {
        Binding(get: { current.edits[keyPath: kp] }, set: { v in edit { $0[keyPath: kp] = v } })
    }

    /// "1.5× · trimmed · mirrored" for the table.
    static func summary(_ e: ClipEdits) -> String {
        var parts: [String] = []
        if abs(e.speed - 1) > 0.001 { parts.append(String(format: "%g×", e.speed)) }
        if e.trimStart > 0 || e.trimEnd != nil { parts.append("trimmed") }
        if e.reverse { parts.append("reversed") }
        if e.mirror { parts.append("mirrored") }
        if e.inPlace { parts.append("in place") }
        if !e.rootMotion { parts.append("no root motion") }
        return parts.joined(separator: " · ")
    }
}
