import AppKit
import EffigyKit
import Foundation

/// An animation file brought into the library from another tool (clip.json). The original file
/// is kept beside it untouched; edits (speed, trim, mirror…) are applied when it's previewed,
/// sent or exported.
struct ImportedClip: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    /// The original file's name (kept in the clip's Source folder).
    var sourceFile: String
    /// "BVH", "glTF", "FBX", "USD" …
    var format: String
    var importedAt: Date
    var sourceFPS: Double
    var sourceDuration: Double
    var report: RetargetReport
    var rating = 0
    var edits = ClipEdits()
    var exportedAs: String?
    var note: String?

    init(id: String, name: String, sourceFile: String, format: String, importedAt: Date, sourceFPS: Double,
         sourceDuration: Double, report: RetargetReport) {
        self.id = id; self.name = name; self.sourceFile = sourceFile; self.format = format; self.importedAt = importedAt
        self.sourceFPS = sourceFPS; self.sourceDuration = sourceDuration; self.report = report
    }

    /// Tolerant decoding, so clips saved by this version open in later ones.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        sourceFile = (try? c.decodeIfPresent(String.self, forKey: .sourceFile)) ?? ""
        format = (try? c.decodeIfPresent(String.self, forKey: .format)) ?? ""
        importedAt = (try? c.decodeIfPresent(Date.self, forKey: .importedAt)) ?? Date()
        sourceFPS = (try? c.decodeIfPresent(Double.self, forKey: .sourceFPS)) ?? 30
        sourceDuration = (try? c.decodeIfPresent(Double.self, forKey: .sourceDuration)) ?? 0
        report = (try? c.decodeIfPresent(RetargetReport.self, forKey: .report))
            ?? RetargetReport(sourceJoints: 0, matchedBones: 0, estimated: [], hasFingers: false, unitScale: 1)
        rating = (try? c.decodeIfPresent(Int.self, forKey: .rating)) ?? 0
        edits = (try? c.decodeIfPresent(ClipEdits.self, forKey: .edits)) ?? ClipEdits()
        exportedAs = (try? c.decodeIfPresent(String.self, forKey: .exportedAs)) ?? nil
        note = (try? c.decodeIfPresent(String.self, forKey: .note)) ?? nil
    }

    func hash(into h: inout Hasher) { h.combine(id) }

    /// Length after edits (seconds).
    var duration: Double { edits.outputDuration(sourceDuration: sourceDuration) }
}

/// Imported clips on disk: ~/Movies/Effigy/_Imported/<id>/ with clip.json, motion.efm (the
/// clip on Effigy's joints) and Source/<original file>.
enum ClipStore {
    static var root: URL {
        let url = SessionStore.root.appendingPathComponent("_Imported", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }
    static func motionURL(_ id: String) -> URL { folder(id).appendingPathComponent("motion.efm") }
    static func sourceURL(_ clip: ImportedClip) -> URL {
        folder(clip.id).appendingPathComponent("Source", isDirectory: true).appendingPathComponent(clip.sourceFile)
    }

    static func clips() -> [ImportedClip] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { SessionStore.read(ImportedClip.self, $0.appendingPathComponent("clip.json")) }
            .sorted { $0.importedAt > $1.importedAt }
    }

    static func save(_ clip: ImportedClip) {
        try? FileManager.default.createDirectory(at: folder(clip.id), withIntermediateDirectories: true)
        SessionStore.write(clip, folder(clip.id).appendingPathComponent("clip.json"))
    }

    static func loadMotion(_ id: String) -> ImportedMotion? {
        guard let d = try? Data(contentsOf: motionURL(id)) else { return nil }
        return try? ImportedMotion(decoding: d)
    }

    /// Writes a new clip: motion first, then a copy of the original, then clip.json last (a
    /// folder without clip.json isn't listed).
    static func create(_ clip: ImportedClip, motion: ImportedMotion, original: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder(clip.id).appendingPathComponent("Source", isDirectory: true),
                               withIntermediateDirectories: true)
        try motion.encoded().write(to: motionURL(clip.id), options: .atomic)
        try? fm.copyItem(at: original, to: sourceURL(clip))
        save(clip)
    }
}

/// Turns files into library clips. BVH and glTF are read directly; FBX, USD and DAE go
/// through Blender (if it's installed) to a temporary .glb first.
enum ClipImporter {
    static var supportedExtensions: Set<String> { AnimationFile.nativeExtensions.union(BlenderConverter.extensions) }

    static func importFile(_ url: URL) throws -> [ImportedClip] {
        let ext = url.pathExtension.lowercased()
        var readURL = url
        var tempFolder: URL?
        var format = ext == "bvh" ? "BVH" : "glTF"
        if !AnimationFile.nativeExtensions.contains(ext) {
            guard BlenderConverter.extensions.contains(ext) else { throw AnimationImportError.unsupported(ext) }
            readURL = try BlenderConverter.convert(url)
            tempFolder = readURL.deletingLastPathComponent()
            format = ext.hasPrefix("usd") ? "USD" : ext.uppercased()
        }
        defer { if let tempFolder { try? FileManager.default.removeItem(at: tempFolder) } }

        let anims = try AnimationFile.read(readURL)
        let stem = url.deletingPathExtension().lastPathComponent
        var clips: [ImportedClip] = []
        var firstError: Error?
        for (k, anim) in anims.enumerated() {
            do {
                let (motion, report) = try AnimationRetarget.toEffigy(anim)
                let name: String
                if anims.count == 1 {
                    name = stem
                } else if anim.name.contains("|") || anim.name == stem {
                    name = "\(stem) \(k + 1)"   // Blender's "Armature|mixamo.com|Layer0"
                } else {
                    name = "\(stem) – \(anim.name)"
                }
                let clip = ImportedClip(id: UUID().uuidString, name: name, sourceFile: url.lastPathComponent, format: format,
                                        importedAt: Date(), sourceFPS: motion.fps, sourceDuration: motion.duration, report: report)
                try ClipStore.create(clip, motion: motion, original: url)
                clips.append(clip)
            } catch {
                firstError = firstError ?? error
            }
        }
        if clips.isEmpty { throw firstError ?? AnimationImportError.noAnimation }
        return clips
    }
}

/// Converts FBX, USD and Collada files to .glb with Blender in the background.
enum BlenderConverter {
    static let extensions: Set<String> = ["fbx", "usd", "usda", "usdc", "usdz", "dae"]

    enum ConvertError: LocalizedError {
        case noBlender(String)
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .noBlender(let ext):
                return "Effigy uses Blender to read .\(ext) files, and Blender isn't installed. Install it from blender.org, or export the animation as BVH or glTF (.glb)."
            case .failed(let why): return "Blender couldn't convert it: \(why)."
            }
        }
    }

    static var blender: URL? {
        var apps: [URL] = []
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.blenderfoundation.blender") { apps.append(u) }
        apps.append(URL(fileURLWithPath: "/Applications/Blender.app"))
        apps.append(URL.homeDirectory.appendingPathComponent("Applications/Blender.app"))
        return apps.map { $0.appendingPathComponent("Contents/MacOS/Blender") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static let script = #"""
    import bpy, sys, traceback
    argv = sys.argv[sys.argv.index("--") + 1:]
    src, dst = argv[0], argv[1]
    try:
        bpy.ops.wm.read_factory_settings(use_empty=True)
        ext = src.lower().rsplit(".", 1)[-1]
        try:
            if ext == "fbx":
                bpy.ops.import_scene.fbx(filepath=src)
            elif ext in ("usd", "usda", "usdc", "usdz"):
                bpy.ops.wm.usd_import(filepath=src)
            elif ext == "dae":
                bpy.ops.wm.collada_import(filepath=src)
            else:
                raise RuntimeError("unsupported file type ." + ext)
        except AttributeError:
            raise RuntimeError("this version of Blender can't open ." + ext + " files")
        if not any(o.type == "ARMATURE" for o in bpy.data.objects):
            raise RuntimeError("there's no skeleton in it")
        if len(bpy.data.actions) == 0:
            raise RuntimeError("there's no animation in it")
        bpy.ops.export_scene.gltf(filepath=dst, export_format="GLB", export_animations=True)
    except Exception as e:
        print("EFFIGY_ERROR: " + str(e).strip().splitlines()[-1] if str(e).strip() else "EFFIGY_ERROR: unknown problem")
        traceback.print_exc()
        sys.stdout.flush()
        sys.exit(1)
    """#

    /// Returns a .glb in a new temporary folder (the caller removes the folder).
    static func convert(_ url: URL) throws -> URL {
        let ext = url.pathExtension.lowercased()
        guard let blender else { throw ConvertError.noBlender(ext) }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("EffigyImport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let scriptURL = temp.appendingPathComponent("convert.py")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let out = temp.appendingPathComponent("converted.glb")

        let p = Process()
        p.executableURL = blender
        p.arguments = ["-b", "--factory-startup", "--python", scriptURL.path, "--", url.path, out.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch {
            try? FileManager.default.removeItem(at: temp)
            throw ConvertError.failed(error.localizedDescription)
        }
        let log = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0, FileManager.default.fileExists(atPath: out.path) else {
            try? FileManager.default.removeItem(at: temp)
            let line = log.components(separatedBy: .newlines).first { $0.hasPrefix("EFFIGY_ERROR: ") }
            throw ConvertError.failed(line.map { String($0.dropFirst(14)) } ?? "it exited with code \(p.terminationStatus)")
        }
        return out
    }
}
