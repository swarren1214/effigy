import AppKit
import EffigyKit
import Foundation

/// One take in the cross-session library.
struct LibraryEntry: Identifiable, Hashable {
    var session: String
    var performer: String
    var take: TakeInfo
    var id: String { session + "/" + take.name }

    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.take == b.take }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// Anything in the library: a captured take or an imported animation.
enum LibraryItem: Identifiable, Hashable {
    case take(LibraryEntry)
    case clip(ImportedClip)

    /// Imported clips are grouped under this name (it's also their Unreal folder).
    static let importedGroup = "Imported"

    var id: String {
        switch self {
        case .take(let e): return e.id
        case .clip(let c): return "clip:" + c.id
        }
    }
    var name: String {
        switch self {
        case .take(let e): return e.take.name
        case .clip(let c): return c.name
        }
    }
    /// Session for takes; "Imported" for clips.
    var group: String {
        switch self {
        case .take(let e): return e.session
        case .clip: return Self.importedGroup
        }
    }
    var performer: String {
        switch self {
        case .take(let e): return e.performer
        case .clip: return ""
        }
    }
    var created: Date {
        switch self {
        case .take(let e): return e.take.createdAt
        case .clip(let c): return c.importedAt
        }
    }
    var duration: Double? {
        switch self {
        case .take(let e): return e.take.duration
        case .clip(let c): return c.duration
        }
    }
    var rating: Int {
        switch self {
        case .take(let e): return e.take.rating
        case .clip(let c): return c.rating
        }
    }
    var exportedAs: String? {
        switch self {
        case .take(let e): return e.take.exportedAs
        case .clip(let c): return c.exportedAs
        }
    }
    /// "3 cameras" for a take, "FBX" for an imported clip.
    var source: String {
        switch self {
        case .take(let e): return "\(e.take.devices.count) camera\(e.take.devices.count == 1 ? "" : "s")"
        case .clip(let c): return c.format
        }
    }
    var clip: ImportedClip? {
        if case .clip(let c) = self { return c }
        return nil
    }
    var entry: LibraryEntry? {
        if case .take(let e) = self { return e }
        return nil
    }
}

extension AppModel {
    /// Every take in every session and every imported clip, newest first.
    func reloadLibrary() {
        library = SessionStore.sessions().flatMap { name -> [LibraryEntry] in
            let performer = SessionStore.load(name)?.performer ?? ""
            return SessionStore.takes(name).map { LibraryEntry(session: name, performer: performer, take: $0) }
        }
        .sorted { $0.take.createdAt > $1.take.createdAt }
        clips = ClipStore.clips()
        let ids = Set(libraryItems.map(\.id))
        librarySelection = librarySelection.filter { ids.contains($0) }
        refreshLibraryPreview()
    }

    var libraryItems: [LibraryItem] { library.map(LibraryItem.take) + clips.map(LibraryItem.clip) }
    var selectedLibraryItems: [LibraryItem] { libraryItems.filter { librarySelection.contains($0.id) } }
    var selectedLibraryEntries: [LibraryEntry] { library.filter { librarySelection.contains($0.id) } }

    func setRating(_ rating: Int, for item: LibraryItem) {
        switch item {
        case .take(let entry):
            var info = entry.take
            info.rating = rating
            SessionStore.save(info, session: entry.session)
            if entry.session == session.name, let i = takes.firstIndex(where: { $0.name == info.name }) { takes[i] = info }
            if let i = library.firstIndex(where: { $0.id == entry.id }) { library[i].take = info }
            if shouldAutoSend(info) {
                var e = entry
                e.take = info
                sendToUnreal([.take(e)])
            }
        case .clip(let clip):
            guard var c = clips.first(where: { $0.id == clip.id }) else { return }
            c.rating = rating
            updateClip(c, refresh: false)
        }
    }

    /// Opens the take in Takes, switching session if needed.
    func open(_ entry: LibraryEntry) {
        if entry.session != session.name { openSession(entry.session) }
        mode = .takes
        select(entry.take.name)
    }

    func revealInFinder(_ items: [LibraryItem]) {
        NSWorkspace.shared.activateFileViewerSelecting(items.map { item in
            switch item {
            case .take(let e): return SessionStore.takeFolder(e.session, e.take.name)
            case .clip(let c):
                let original = ClipStore.sourceURL(c)
                return FileManager.default.fileExists(atPath: original.path) ? original : ClipStore.folder(c.id)
            }
        })
    }

    /// Asset name: the session's performer (or the default character name in Settings) and the
    /// take or clip name.
    func assetName(for item: LibraryItem) -> String {
        let who = item.performer.trimmingCharacters(in: .whitespaces).isEmpty ? settings.characterName : item.performer
        let what = item.name.trimmingCharacters(in: .whitespaces).isEmpty ? "Clip" : item.name
        return "A_\(UnrealInbox.safeName(who))_\(UnrealInbox.safeName(what))"
    }

    // MARK: Imported clips

    /// Imports animation files into the library, one by one off the main actor.
    func importAnimations(_ urls: [URL]) {
        guard importProgress == nil else { return }
        let supported = ClipImporter.supportedExtensions
        let files = urls.filter { supported.contains($0.pathExtension.lowercased()) }
        let skipped = urls.count - files.count
        guard !files.isEmpty else {
            notify(.warning, "Nothing to import",
                   "Effigy imports .bvh, .glb and .gltf, and .fbx, .usd, .usdz and .dae when Blender is installed.")
            return
        }
        importProgress = (0, files.count)
        Task { [weak self] in
            var added: [ImportedClip] = []
            var problems: [String] = []
            for (k, url) in files.enumerated() {
                let result: Result<[ImportedClip], Error> = await Task.detached(priority: .userInitiated) {
                    Result { try ClipImporter.importFile(url) }
                }.value
                guard let self else { return }
                switch result {
                case .success(let c): added += c
                case .failure(let e): problems.append("\(url.lastPathComponent): \(e.localizedDescription)")
                }
                self.importProgress = (k + 1, files.count)
            }
            guard let self else { return }
            self.importProgress = nil
            self.reloadLibrary()
            if !added.isEmpty {
                self.librarySelection = Set(added.map { LibraryItem.clip($0).id })
                self.refreshLibraryPreview()
            }
            let what = "Imported \(added.count) animation\(added.count == 1 ? "" : "s")"
            var detail = added.isEmpty ? "" : "Select one to preview it and change its speed, trim or direction."
            if skipped > 0 { detail += " Skipped \(skipped) file\(skipped == 1 ? "" : "s") Effigy can't read." }
            if problems.isEmpty {
                self.notify(.success, what, detail.trimmingCharacters(in: .whitespaces))
            } else {
                self.notify(added.isEmpty ? .error : .warning, added.isEmpty ? "Couldn't import" : what,
                            problems.joined(separator: " "))
            }
        }
    }

    /// Saves a clip's name, rating or edits and refreshes its preview.
    func updateClip(_ clip: ImportedClip, refresh: Bool = true) {
        ClipStore.save(clip)
        if let i = clips.firstIndex(where: { $0.id == clip.id }) { clips[i] = clip }
        if refresh { refreshLibraryPreview() }
    }

    func deleteClips(_ list: [ImportedClip]) {
        var moved = 0
        for c in list {
            if (try? FileManager.default.trashItem(at: ClipStore.folder(c.id), resultingItemURL: nil)) != nil { moved += 1 }
            clipMotions[c.id] = nil
        }
        reloadLibrary()
        notify(moved == list.count ? .success : .warning,
               "Moved \(moved) animation\(moved == 1 ? "" : "s") to the Trash",
               moved == list.count ? nil : "Some couldn't be moved; they're still in the library.")
    }

    // MARK: Preview

    /// Solves the one selected item for the library preview. Re-runs (debounced) when a clip's
    /// edits change, so the preview always shows what would be sent.
    func refreshLibraryPreview() {
        let items = selectedLibraryItems
        guard items.count == 1, let item = items.first else {
            libraryPreviewTask?.cancel()
            libraryPreview = nil
            libraryPreviewItemID = nil
            libraryPreviewKey = nil
            libraryPreviewLoading = false
            return
        }
        let key: String
        switch item {
        case .take(let e): key = "\(e.id)|\(e.take.cleanup)|\(e.take.handPoses ?? [])"
        case .clip(let c): key = "\(c.id)|\(c.edits)"
        }
        guard key != libraryPreviewKey else { return }
        libraryPreviewKey = key
        libraryPreviewTask?.cancel()
        if libraryPreviewItemID != item.id {
            libraryPreview = nil
            libraryPlayhead = 0
        }
        libraryPreviewLoading = true
        let cached = item.clip.flatMap { clipMotions[$0.id] }
        let sameItem = libraryPreviewItemID == item.id
        libraryPreviewTask = Task { [weak self] in
            if sameItem { try? await Task.sleep(for: .milliseconds(90)) }   // let slider drags settle
            guard !Task.isCancelled else { return }
            let result: (ProcessedTake?, ImportedMotion?) = await Task.detached(priority: .userInitiated) {
                switch item {
                case .take(let e):
                    let take = AppModel.load(folder: SessionStore.takeFolder(e.session, e.take.name), info: e.take,
                                             calibrations: SessionStore.loadCalibration(e.session),
                                             rest: SessionStore.loadPerformer(e.session))
                    return (take, nil)
                case .clip(let c):
                    guard let motion = cached ?? ClipStore.loadMotion(c.id) else { return (nil, nil) }
                    return (motion.process(c.edits), motion)
                }
            }.value
            guard let self, !Task.isCancelled, self.libraryPreviewKey == key else { return }
            if let motion = result.1, let c = item.clip { self.clipMotions[c.id] = motion }
            self.libraryPreview = result.0
            self.libraryPreviewItemID = item.id
            if let p = result.0 { self.libraryPlayhead = min(self.libraryPlayhead, max(0, p.frames.count - 1)) }
            self.libraryPreviewLoading = false
        }
    }

    // MARK: Send and export

    /// Sends each item to the Unreal inbox. Takes are processed with their own session's
    /// calibration and performer; clips with their edits.
    func sendToUnreal(_ items: [LibraryItem]) {
        let project = settings.unrealProjectPath
        let retarget = settings.retargetSpec
        let restartNote = prepareAutoImport()
        let tail = restartNote ?? (settings.autoImport ? "Unreal imports them while the editor is open."
                                                       : "In Unreal run Inbox/import_inbox.py.")
        let names = Dictionary(uniqueKeysWithValues: items.map { ($0.id, assetName(for: $0)) })
        runBatch(items, verb: "Sent", tail: tail) { item, processed in
            var extras = UnrealInbox.Extras(retargetTo: retarget)
            if case .take(let entry) = item {
                let folder = SessionStore.takeFolder(entry.session, entry.take.name)
                extras = UnrealInbox.Extras(faceSlate: entry.take.faceSlate, faceTake: entry.take.faceTake,
                                            wallClockStart: entry.take.wallClockStart, retargetTo: retarget)
                if let file = entry.take.audioFile, let start = entry.take.audioStartMac {
                    extras.audio = folder.appendingPathComponent(file)
                    extras.audioOffset = start - processed.startMacTime
                }
                if let shot = AppModel.shotCamera(folder: folder, info: entry.take,
                                                  calibrations: SessionStore.loadCalibration(entry.session), take: processed) {
                    extras.camera = shot.camera
                    extras.plate = shot.plate
                }
                if retarget != "none", AppModel.retargetMode(entry.take, withCamera: extras.camera != nil) == .positions {
                    extras.contacts = ContactGoals.build(take: processed, mode: .positions)
                }
            }
            let url = try UnrealInbox.send(processed, assetName: names[item.id]!, session: item.group, projectPath: project, extras: extras)
            return url.lastPathComponent
        }
    }

    /// Writes each item as a file into `folder`.
    func export(_ items: [LibraryItem], to folder: URL, format: ExportFormat) {
        let names = Dictionary(uniqueKeysWithValues: items.map { ($0.id, assetName(for: $0)) })
        runBatch(items, verb: "Exported", tail: "Files are in \(folder.lastPathComponent).") { item, processed in
            let name = names[item.id]!
            let url = folder.appendingPathComponent(name).appendingPathExtension(format == .glb ? "glb" : "bvh")
            try Exporter.write(processed, name: name, format: format, to: url)
            return url.lastPathComponent
        }
    }

    /// Processes items one by one off the main actor and hands each result to `work`.
    /// `work` returns what to record as the item's export.
    private func runBatch(_ items: [LibraryItem], verb: String, tail: String,
                          work: @escaping @Sendable (LibraryItem, ProcessedTake) throws -> String) {
        guard libraryProgress == nil, !items.isEmpty else { return }
        libraryProgress = (0, items.count)
        // Runs on the main actor; only the processing hops off it.
        Task { [weak self] in
            var ok = 0
            var problems: [String] = []
            for (k, item) in items.enumerated() {
                let result: Result<String, Error> = await Task.detached(priority: .userInitiated) {
                    let processed: ProcessedTake?
                    switch item {
                    case .take(let entry):
                        processed = AppModel.load(folder: SessionStore.takeFolder(entry.session, entry.take.name), info: entry.take,
                                                  calibrations: SessionStore.loadCalibration(entry.session),
                                                  rest: SessionStore.loadPerformer(entry.session))
                    case .clip(let clip):
                        processed = ClipStore.loadMotion(clip.id)?.process(clip.edits)
                    }
                    guard let processed else {
                        return .failure(NSError(domain: "Effigy", code: 4, userInfo: [NSLocalizedDescriptionKey: "no body tracked"]))
                    }
                    return Result { try work(item, processed) }
                }.value
                guard let self else { return }
                switch result {
                case .success(let file):
                    ok += 1
                    switch item {
                    case .take(let entry):
                        var info = entry.take
                        info.exportedAs = file
                        SessionStore.save(info, session: entry.session)
                        if let i = self.library.firstIndex(where: { $0.id == entry.id }) { self.library[i].take = info }
                    case .clip(let clip):
                        if var c = self.clips.first(where: { $0.id == clip.id }) {
                            c.exportedAs = file
                            self.updateClip(c, refresh: false)
                        }
                    }
                case .failure(let e):
                    problems.append("\(item.name): \(e.localizedDescription)")
                }
                self.libraryProgress = (k + 1, items.count)
            }
            guard let self else { return }
            self.libraryProgress = nil
            let what = "\(verb) \(ok) of \(items.count) item\(items.count == 1 ? "" : "s")"
            if problems.isEmpty {
                self.notify(.success, what, tail)
            } else {
                self.notify(ok == 0 ? .error : .warning, what,
                            (ok > 0 ? tail + " " : "") + "Problems: " + problems.joined(separator: "; "))
            }
            self.takes = SessionStore.takes(self.session.name)
        }
    }
}
