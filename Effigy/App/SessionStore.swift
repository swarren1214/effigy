import EffigyKit
import Foundation

/// App settings (Application Support/Effigy/settings.json).
struct AppSettings: Codable, Equatable {
    var unrealProjectPath = ""
    var characterName = "Ash"
    var previewFPS = 12
    var exportFormat: ExportFormat = .glb
    var lastSession: String?

    // Live Link (Phase 3)
    var liveLinkEnabled = false
    var liveLinkHost = "127.0.0.1"
    var liveLinkPort = 54_321
    var liveLinkSubject = "Effigy"

    // Live Link Face (Phase 3)
    var faceEnabled = false
    var faceHost = ""
    var facePort = 8000
    var faceStartAddress = "/RecordStart"
    var faceStopAddress = "/RecordStop"

    // Dialogue audio (Phase 3)
    var audioEnabled = true
    var audioDeviceUID = ""

    // Final pass (Phase 4)
    var finalPassAutomatically = true

    // Unreal hand-off (Phase 6)
    /// Install the HearthInbox plugin so Unreal imports takes by itself while it's open.
    var autoImport = true
    var retargetToMetaHuman = true
    /// "" = the first MetaHuman in the project; else a folder, Blueprint or body mesh path.
    var metaHumanTarget = ""
    /// Send a take to Unreal as soon as it's rated this many stars or more (0 = off).
    var autoSendRating = 0

    // Take preview
    /// A rigged character file for the preview; "" = the bundled character, "mannequin" = the capsule figure.
    var previewCharacterPath = ""

    // Mac cameras (webcams) to reopen at launch
    var macCameraIDs: [String] = []

    /// Check GitHub for new versions and download them in the background.
    var autoUpdate = true

    /// Where NVIDIA GEM-X is checked out on this Mac (experimental second reading of the shot camera).
    var gemxFolder = "~/Developer/gem-x"

    var retargetSpec: String { retargetToMetaHuman ? metaHumanTarget.trimmingCharacters(in: .whitespaces) : "none" }

    init() {}

    /// Tolerant decoding: settings saved by an older version keep their values and pick up
    /// defaults for anything new.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ d: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? d }
        let d = AppSettings()
        unrealProjectPath = v(.unrealProjectPath, d.unrealProjectPath)
        characterName = v(.characterName, d.characterName)
        previewFPS = v(.previewFPS, d.previewFPS)
        exportFormat = v(.exportFormat, d.exportFormat)
        lastSession = (try? c.decodeIfPresent(String.self, forKey: .lastSession)) ?? nil
        liveLinkEnabled = v(.liveLinkEnabled, d.liveLinkEnabled)
        liveLinkHost = v(.liveLinkHost, d.liveLinkHost)
        liveLinkPort = v(.liveLinkPort, d.liveLinkPort)
        liveLinkSubject = v(.liveLinkSubject, d.liveLinkSubject)
        faceEnabled = v(.faceEnabled, d.faceEnabled)
        faceHost = v(.faceHost, d.faceHost)
        facePort = v(.facePort, d.facePort)
        faceStartAddress = v(.faceStartAddress, d.faceStartAddress)
        faceStopAddress = v(.faceStopAddress, d.faceStopAddress)
        audioEnabled = v(.audioEnabled, d.audioEnabled)
        audioDeviceUID = v(.audioDeviceUID, d.audioDeviceUID)
        finalPassAutomatically = v(.finalPassAutomatically, d.finalPassAutomatically)
        autoImport = v(.autoImport, d.autoImport)
        retargetToMetaHuman = v(.retargetToMetaHuman, d.retargetToMetaHuman)
        metaHumanTarget = v(.metaHumanTarget, d.metaHumanTarget)
        autoSendRating = v(.autoSendRating, d.autoSendRating)
        previewCharacterPath = v(.previewCharacterPath, d.previewCharacterPath)
        macCameraIDs = v(.macCameraIDs, d.macCameraIDs)
        autoUpdate = v(.autoUpdate, d.autoUpdate)
        gemxFolder = v(.gemxFolder, d.gemxFolder)
    }

    static var folder: URL {
        let url = URL.applicationSupportDirectory.appendingPathComponent("Effigy", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func load() -> AppSettings {
        guard let d = try? Data(contentsOf: folder.appendingPathComponent("settings.json")),
              let s = try? JSONDecoder().decode(AppSettings.self, from: d) else { return AppSettings() }
        return s
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(self).write(to: Self.folder.appendingPathComponent("settings.json"))
    }

    /// Stable ID for this Mac (used by cameras to find their pairing key).
    static var macID: String {
        let key = "effigy.macID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }
}

/// session.json
struct SessionInfo: Codable, Equatable {
    var name: String
    var createdAt: Date
    var performer: String
    /// Camera name and colour per device ID, so a phone keeps its letter across reconnects.
    var cameras: [String: CameraAssignment] = [:]
    var notes = ""
    /// The camera that films the shot (device ID); every other camera is a witness. New takes
    /// start with it as their shot camera.
    var heroCameraID: String?
}

struct CameraAssignment: Codable, Equatable {
    var name: String
    var colorIndex: Int
    var placement: String
}

/// Sessions on disk under ~/Movies/Effigy/<Session>/.
enum SessionStore {
    static var root: URL {
        let url = URL.moviesDirectory.appendingPathComponent("Effigy", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func folder(_ session: String) -> URL { root.appendingPathComponent(session, isDirectory: true) }
    static func takesFolder(_ session: String) -> URL { folder(session).appendingPathComponent("Takes", isDirectory: true) }
    static func takeFolder(_ session: String, _ take: String) -> URL { takesFolder(session).appendingPathComponent(take, isDirectory: true) }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func sessions() -> [String] {
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return items.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("session.json").path) }
            .sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
            .map(\.lastPathComponent)
    }

    static func createSession(named name: String, performer: String) -> SessionInfo {
        let info = SessionInfo(name: name, createdAt: Date(), performer: performer)
        try? FileManager.default.createDirectory(at: takesFolder(name), withIntermediateDirectories: true)
        save(info)
        return info
    }

    static func load(_ name: String) -> SessionInfo? { read(SessionInfo.self, folder(name).appendingPathComponent("session.json")) }
    static func save(_ info: SessionInfo) { write(info, folder(info.name).appendingPathComponent("session.json")) }

    static func loadCalibration(_ session: String) -> [String: DeviceCalibration] {
        read([String: DeviceCalibration].self, folder(session).appendingPathComponent("calibration.json")) ?? [:]
    }
    static func saveCalibration(_ c: [String: DeviceCalibration], session: String) {
        write(c, folder(session).appendingPathComponent("calibration.json"))
    }

    static func loadPerformer(_ session: String) -> RestSkeleton? {
        read(RestSkeleton.self, folder(session).appendingPathComponent("performer.json"))
    }
    static func savePerformer(_ r: RestSkeleton, session: String) {
        write(r, folder(session).appendingPathComponent("performer.json"))
    }

    static func takes(_ session: String) -> [TakeInfo] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: takesFolder(session), includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { read(TakeInfo.self, $0.appendingPathComponent("take.json")) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    static func save(_ take: TakeInfo, session: String) {
        let f = takeFolder(session, take.name)
        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
        write(take, f.appendingPathComponent("take.json"))
    }

    static func read<T: Decodable>(_ t: T.Type, _ url: URL) -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(T.self, from: d)
    }

    static func write<T: Encodable>(_ v: T, _ url: URL) {
        try? encoder.encode(v).write(to: url, options: .atomic)
    }
}

private extension URL {
    var creationDate: Date? { (try? resourceValues(forKeys: [.creationDateKey]))?.creationDate }
}
