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

extension AppModel {
    /// Every take in every session, newest first.
    func reloadLibrary() {
        library = SessionStore.sessions().flatMap { name -> [LibraryEntry] in
            let performer = SessionStore.load(name)?.performer ?? ""
            return SessionStore.takes(name).map { LibraryEntry(session: name, performer: performer, take: $0) }
        }
        .sorted { $0.take.createdAt > $1.take.createdAt }
        librarySelection = librarySelection.filter { id in library.contains { $0.id == id } }
    }

    var selectedLibraryEntries: [LibraryEntry] { library.filter { librarySelection.contains($0.id) } }

    func setRating(_ rating: Int, for entry: LibraryEntry) {
        var info = entry.take
        info.rating = rating
        SessionStore.save(info, session: entry.session)
        if entry.session == session.name, let i = takes.firstIndex(where: { $0.name == info.name }) { takes[i] = info }
        if let i = library.firstIndex(where: { $0.id == entry.id }) { library[i].take = info }
        if shouldAutoSend(info) {
            var e = entry
            e.take = info
            sendToUnreal([e])
        }
    }

    /// Opens the take in Takes, switching session if needed.
    func open(_ entry: LibraryEntry) {
        if entry.session != session.name { openSession(entry.session) }
        mode = .takes
        select(entry.take.name)
    }

    func revealInFinder(_ entries: [LibraryEntry]) {
        NSWorkspace.shared.activateFileViewerSelecting(entries.map { SessionStore.takeFolder($0.session, $0.take.name) })
    }

    /// Asset name for a library take: the session's performer, falling back to the default
    /// character name in Settings.
    func assetName(for entry: LibraryEntry) -> String {
        let who = entry.performer.trimmingCharacters(in: .whitespaces).isEmpty ? settings.characterName : entry.performer
        return "A_\(UnrealInbox.safeName(who))_\(UnrealInbox.safeName(entry.take.name))"
    }

    /// Sends each take to the Unreal inbox, processing it with its own session's calibration
    /// and performer.
    func sendToUnreal(_ entries: [LibraryEntry]) {
        let project = settings.unrealProjectPath
        let retarget = settings.retargetSpec
        let restartNote = prepareAutoImport()
        let tail = restartNote ?? (settings.autoImport ? "Unreal imports them while the editor is open."
                                                       : "In Unreal run Inbox/import_inbox.py.")
        let names = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, assetName(for: $0)) })
        runBatch(entries, verb: "Sent", tail: tail) { entry, processed in
            let folder = SessionStore.takeFolder(entry.session, entry.take.name)
            var extras = UnrealInbox.Extras(faceSlate: entry.take.faceSlate, faceTake: entry.take.faceTake,
                                            wallClockStart: entry.take.wallClockStart, retargetTo: retarget)
            if let file = entry.take.audioFile, let start = entry.take.audioStartMac {
                extras.audio = folder.appendingPathComponent(file)
                extras.audioOffset = start - processed.startMacTime
            }
            let url = try UnrealInbox.send(processed, assetName: names[entry.id]!, session: entry.session, projectPath: project, extras: extras)
            return url.lastPathComponent
        }
    }

    /// Writes each take as a file into `folder`.
    func export(_ entries: [LibraryEntry], to folder: URL, format: ExportFormat) {
        let names = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, assetName(for: $0)) })
        runBatch(entries, verb: "Exported", tail: "Files are in \(folder.lastPathComponent).") { entry, processed in
            let name = names[entry.id]!
            let url = folder.appendingPathComponent(name).appendingPathExtension(format == .glb ? "glb" : "bvh")
            try Exporter.write(processed, name: name, format: format, to: url)
            return url.lastPathComponent
        }
    }

    /// Processes takes one by one off the main actor and hands each result to `work`.
    /// `work` returns what to record as the take's export.
    private func runBatch(_ entries: [LibraryEntry], verb: String, tail: String,
                          work: @escaping @Sendable (LibraryEntry, ProcessedTake) throws -> String) {
        guard libraryProgress == nil, !entries.isEmpty else { return }
        libraryProgress = (0, entries.count)
        // Runs on the main actor; only the processing hops off it.
        Task { [weak self] in
            var ok = 0
            var problems: [String] = []
            for (k, entry) in entries.enumerated() {
                let result: Result<String, Error> = await Task.detached(priority: .userInitiated) {
                    let folder = SessionStore.takeFolder(entry.session, entry.take.name)
                    guard let processed = AppModel.load(folder: folder, info: entry.take,
                                                        calibrations: SessionStore.loadCalibration(entry.session),
                                                        rest: SessionStore.loadPerformer(entry.session)) else {
                        return .failure(NSError(domain: "Effigy", code: 4, userInfo: [NSLocalizedDescriptionKey: "no body tracked"]))
                    }
                    return Result { try work(entry, processed) }
                }.value
                guard let self else { return }
                switch result {
                case .success(let file):
                    ok += 1
                    var info = entry.take
                    info.exportedAs = file
                    SessionStore.save(info, session: entry.session)
                    if let i = self.library.firstIndex(where: { $0.id == entry.id }) { self.library[i].take = info }
                case .failure(let e):
                    problems.append("\(entry.take.name): \(e.localizedDescription)")
                }
                self.libraryProgress = (k + 1, entries.count)
            }
            guard let self else { return }
            self.libraryProgress = nil
            let what = "\(verb) \(ok) of \(entries.count) take\(entries.count == 1 ? "" : "s")"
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
