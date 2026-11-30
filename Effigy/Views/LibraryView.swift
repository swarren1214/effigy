import AppKit
import EffigyKit
import SwiftUI
import UniformTypeIdentifiers

/// Every take from every session in one table: find takes, rate them, and send or export
/// many at once.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var minRating = 0
    @State private var sessionFilter = ""
    @State private var sortOrder = [KeyPathComparator(\LibraryRow.created, order: .reverse)]

    var body: some View {
        @Bindable var model = model
        Table(rows, selection: $model.librarySelection, sortOrder: $sortOrder) {
            TableColumn("Take", value: \.take) { r in
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.take).fontWeight(.medium)
                    if r.final { Text("Final pass").font(.caption2).foregroundStyle(.secondary) }
                }
            }
            TableColumn("Session", value: \.session)
            TableColumn("Performer", value: \.performer)
            TableColumn("Recorded", value: \.created) { r in
                Text(r.created, format: .dateTime.month(.abbreviated).day().hour().minute())
            }
            TableColumn("Length", value: \.duration) { r in
                Text(r.duration > 0 ? Duration.seconds(r.duration).formatted(.time(pattern: .minuteSecond)) : "—")
                    .monospacedDigit()
            }
            .width(60)
            TableColumn("Rating", value: \.rating) { r in
                StarRating(rating: r.rating) { model.setRating($0, for: r.entry) }
            }
            .width(90)
            TableColumn("Cameras", value: \.cameras) { r in Text("\(r.cameras)").monospacedDigit() }
                .width(60)
            TableColumn("Sent as", value: \.exported) { r in
                Text(r.exported.isEmpty ? "—" : r.exported).foregroundStyle(r.exported.isEmpty ? .tertiary : .secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .contextMenu(forSelectionType: LibraryEntry.ID.self) { ids in
            let entries = model.library.filter { ids.contains($0.id) }
            if entries.count == 1, let e = entries.first {
                Button("Open in Takes") { model.open(e) }
            }
            Button("Send to Unreal") { model.sendToUnreal(entries) }
                .disabled(model.libraryProgress != nil)
            Button("Show in Finder") { model.revealInFinder(entries) }
        } primaryAction: { ids in
            if let id = ids.first, let e = model.library.first(where: { $0.id == id }) { model.open(e) }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search takes, sessions, performers")
        .safeAreaInset(edge: .top) { filterBar }
        .overlay {
            if model.library.isEmpty {
                ContentUnavailableView("No takes yet", systemImage: "film.stack",
                                       description: Text("Takes you record in any session show up here."))
            } else if rows.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .onAppear { model.reloadLibrary() }
    }

    private var filterBar: some View {
        HStack(spacing: 12) {
            Picker("Session", selection: $sessionFilter) {
                Text("All sessions").tag("")
                ForEach(Array(Set(model.library.map(\.session))).sorted(), id: \.self) { Text($0).tag($0) }
            }
            .fixedSize()
            Picker("Rating", selection: $minRating) {
                Text("Any rating").tag(0)
                ForEach(1...5, id: \.self) { n in Text(String(repeating: "★", count: n) + (n < 5 ? " or more" : "")).tag(n) }
            }
            .fixedSize()
            Spacer()
            Text("\(rows.count) of \(model.library.count) takes").font(.callout).foregroundStyle(.secondary)
            Button("Refresh", systemImage: "arrow.clockwise") { model.reloadLibrary() }
                .labelStyle(.iconOnly)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.bar)
    }

    private var rows: [LibraryRow] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return model.library
            .filter { $0.take.rating >= minRating }
            .filter { sessionFilter.isEmpty || $0.session == sessionFilter }
            .filter { q.isEmpty || [$0.take.name, $0.session, $0.performer].contains { $0.lowercased().contains(q) } }
            .map(LibraryRow.init)
            .sorted(using: sortOrder)
    }
}

/// Flat, sortable values for the table.
struct LibraryRow: Identifiable {
    let entry: LibraryEntry
    var id: String { entry.id }
    var take: String { entry.take.name }
    var session: String { entry.session }
    var performer: String { entry.performer }
    var created: Date { entry.take.createdAt }
    var duration: Double { entry.take.duration ?? 0 }
    var rating: Int { entry.take.rating }
    var cameras: Int { entry.take.devices.count }
    var exported: String { entry.take.exportedAs ?? "" }
    var final: Bool { entry.take.finalPassDone == true }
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

/// Batch actions for the library selection.
struct LibraryInspector: View {
    @Environment(AppModel.self) private var model
    @State private var format: ExportFormat = .glb

    var body: some View {
        let entries = model.selectedLibraryEntries
        Form {
            Section {
                if entries.isEmpty {
                    Text("Select takes to send or export them together. ⌘-click or ⇧-click to pick several.")
                        .foregroundStyle(.secondary)
                } else {
                    LabeledContent("Selected", value: "\(entries.count) take\(entries.count == 1 ? "" : "s")")
                    LabeledContent("Total length", value: Duration.seconds(entries.compactMap(\.take.duration).reduce(0, +))
                        .formatted(.time(pattern: .minuteSecond)))
                    let sessions = Set(entries.map(\.session))
                    LabeledContent("Sessions", value: sessions.count == 1 ? sessions.first! : "\(sessions.count)")
                    let noFinal = entries.filter { $0.take.finalPassDone != true }.count
                    if noFinal > 0 {
                        Label("\(noFinal) without the final pass: fingers stay relaxed and lost joints aren't filled.",
                              systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Unreal") {
                Button("Send to Unreal", systemImage: "paperplane") { model.sendToUnreal(entries) }
                    .disabled(entries.isEmpty || model.libraryProgress != nil || model.settings.unrealProjectPath.isEmpty)
                Text("Each take is processed with its own session's calibration and performer, then dropped into the project's Inbox.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Export files") {
                Picker("Format", selection: $format) {
                    Text("glTF (.glb)").tag(ExportFormat.glb)
                    Text("BVH").tag(ExportFormat.bvh)
                }
                Button("Export…", systemImage: "square.and.arrow.up") { chooseFolder(entries) }
                    .disabled(entries.isEmpty || model.libraryProgress != nil)
            }
            if let p = model.libraryProgress {
                Section {
                    ProgressView(value: Double(p.done), total: Double(max(1, p.total))) {
                        Text("Processing \(min(p.done + 1, p.total)) of \(p.total)…")
                    }
                }
            } else if let m = model.libraryMessage {
                Section { Text(m).font(.callout).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
    }

    private func chooseFolder(_ entries: [LibraryEntry]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export Here"
        if panel.runModal() == .OK, let url = panel.url {
            model.export(entries, to: url, format: format)
        }
    }
}
