import Foundation
import UnrealDrop

/// Hands approved takes to the Unreal project through UnrealDrop, the inbox Effigy shares with
/// Reliquary:
///
///   <Project>/Inbox/Effigy/<Session>/<Asset>.glb (+ .wav, + .drop.json)
///   <Project>/Inbox/import_inbox.py      (Tools → Execute Python Script… in Unreal)
///
/// The inbox sits outside Content/ on purpose, so Unreal never auto-imports half-written files.
public enum UnrealInbox {
    public enum InboxError: LocalizedError {
        case noProject
        public var errorDescription: String? { "Choose your Unreal project in Settings first." }
    }

    /// The folder that holds the .uproject, from a path to the .uproject or its folder.
    public static func projectFolder(_ path: String) -> URL? { UnrealProject(path: path)?.folder }

    /// Extra files and facts that travel with a take.
    public struct Extras: Sendable {
        /// Dialogue WAV recorded on the Mac.
        public var audio: URL?
        /// Seconds from body frame 0 to the start of the audio (negative = audio starts earlier).
        public var audioOffset: Double
        /// Live Link Face slate and take, so the face can be found and lined up in Unreal.
        public var faceSlate: String?
        public var faceTake: Int?
        public var wallClockStart: Date?
        /// What Unreal retargets the take to: "" = the first MetaHuman in the project, a
        /// MetaHuman's folder, Blueprint or body mesh path, or "none" to keep the Effigy skeleton.
        public var retargetTo: String
        /// A recorded camera to rebuild as a Cine Camera in the take's Level Sequence, and its
        /// video to use as a reference plate.
        public var camera: ShotCamera?
        public var plate: URL?
        /// Where the performer's hips, feet and hands were, so the retargeted character can be
        /// held over them (framing-safe retarget).
        public var contacts: ContactGoals?

        public init(audio: URL? = nil, audioOffset: Double = 0, faceSlate: String? = nil, faceTake: Int? = nil,
                    wallClockStart: Date? = nil, retargetTo: String = "") {
            self.audio = audio; self.audioOffset = audioOffset; self.faceSlate = faceSlate; self.faceTake = faceTake
            self.wallClockStart = wallClockStart; self.retargetTo = retargetTo
        }
    }

    /// Content Browser folder for a session's takes.
    public static func destination(session: String) -> String { "/Game/Effigy/\(safeName(session))" }

    @discardableResult
    public static func send(_ take: ProcessedTake, assetName: String, session: String, projectPath: String,
                            extras: Extras = Extras()) throws -> URL {
        guard UnrealProject(path: projectPath) != nil else { throw InboxError.noProject }
        var options: [String: String] = [
            "fps": String(take.fps),
            "frames": String(take.frames.count),
            "audioOffsetSeconds": String(extras.audioOffset)
        ]
        if let s = extras.faceSlate { options["faceSlate"] = s }
        if let t = extras.faceTake { options["faceTake"] = String(t) }
        if let d = extras.wallClockStart { options["wallClockStart"] = ISO8601DateFormatter().string(from: d) }
        options["retargetTo"] = extras.retargetTo
        var companions: [String: (String, UnrealDrop.Source)] = [:]
        if let audio = extras.audio, FileManager.default.fileExists(atPath: audio.path) {
            companions["audio"] = ("\(assetName).wav", .file(audio))
        }
        if let camera = extras.camera {
            companions["camera"] = ("\(assetName).camera.json", .data(try camera.encoded()))
            options["heroCamera"] = camera.cameraName
            if let plate = extras.plate, FileManager.default.fileExists(atPath: plate.path) {
                companions["plate"] = ("\(assetName).\(plate.pathExtension.isEmpty ? "mov" : plate.pathExtension)", .file(plate))
            }
        }
        if let contacts = extras.contacts {
            companions["contacts"] = ("\(assetName).contacts.json", .data(try contacts.encoded()))
            options["contactGoals"] = contacts.mode.rawValue
        }
        return try UnrealDrop.deliver(projectPath: projectPath, tool: "Effigy", group: session, kind: .animation,
                                      destination: destination(session: session),
                                      main: ("\(assetName).glb", .data(GLBWriter.data(for: take, name: assetName))),
                                      companions: companions, options: options)
    }

    public static func safeName(_ s: String) -> String { UnrealDrop.safeName(s) }

    /// Installs or updates the HearthInbox editor plugin, which imports drops automatically while
    /// Unreal is open. Returns true when newly installed (Unreal must be restarted once).
    @discardableResult
    public static func installAutoImport(projectPath: String) throws -> Bool {
        try UnrealDrop.installEditorPlugin(projectPath: projectPath)
    }

    public static func isAutoImportInstalled(projectPath: String) -> Bool {
        UnrealProject(path: projectPath).map(UnrealDrop.isEditorPluginInstalled) ?? false
    }
}
