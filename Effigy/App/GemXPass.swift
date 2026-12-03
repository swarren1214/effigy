import AVFoundation
import EffigyKit
import Foundation

/// Reads a body from one camera's recording with NVIDIA GEM-X (One-to-One Shot Plan, S3).
/// GEM-X runs in its own Python, from a checkout on this Mac; `effigy_gemx.py` in the app is
/// the bridge. The result is saved as `<Cam>.gemx.joints`, in the same form as the phone's
/// own recording, so the rest of Effigy treats it like any camera.
enum GemXPass {
    struct Result: Sendable {
        var frames: Int
        var seconds: Double
        var device: String
    }

    enum Failure: LocalizedError {
        case notInstalled(String)
        case noScript
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled(let folder): return "GEM-X isn't set up in \(folder)."
            case .noScript: return "Effigy's GEM-X bridge is missing from the app."
            case .failed(let why): return why
            }
        }
    }

    static func root(_ folder: String) -> URL {
        URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// The checkout has its Python, its models and its body model.
    static func isInstalled(_ folder: String) -> Bool {
        let r = root(folder), fm = FileManager.default
        return ["/.venv/bin/python", "/weights/body_video_native77.yaml", "/weights/body_s240000.ckpt",
                "/weights/vitpose.pth", "/weights/yolox_humanart.onnx", "/assets/soma/SOMA_neutral.npz"]
            .allSatisfy { fm.fileExists(atPath: r.path + $0) }
    }

    /// Keeps the last lines the script printed, for the error message.
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) {
            lock.withLock {
                lines.append(line)
                if lines.count > 40 { lines.removeFirst(lines.count - 40) }
            }
        }
        var problem: String? {
            lock.withLock {
                if let e = lines.last(where: { $0.hasPrefix("EFFIGY_ERROR: ") }) { return String(e.dropFirst(14)) }
                return lines.last { !$0.hasPrefix("PROGRESS") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            }
        }
    }

    /// `joints` is the phone's own recording for this camera: it supplies the camera movement.
    static func run(video: URL, joints: URL, info: CameraInfo, output: URL, folder: String,
                    progress: @escaping @Sendable (Double, String) -> Void) async throws -> Result {
        guard isInstalled(folder) else { throw Failure.notInstalled(folder) }
        guard let script = Bundle.main.url(forResource: "effigy_gemx", withExtension: "py") else { throw Failure.noScript }
        let home = root(folder)
        let duration = try await AVURLAsset(url: video).load(.duration).seconds
        return try await Task.detached(priority: .userInitiated) {
            let recorded = try JointsFile.read(joints)
            let fm = FileManager.default
            let temp = fm.temporaryDirectory.appendingPathComponent("effigy-gemx-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: temp, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: temp) }
            let jobURL = temp.appendingPathComponent("job.json"), outURL = temp.appendingPathComponent("out.json")
            try JSONEncoder().encode(GemX.job(video: video, info: info, path: recorded, duration: duration)).write(to: jobURL)

            let p = Process()
            p.executableURL = home.appendingPathComponent(".venv/bin/python")
            p.arguments = [script.path, "--job", jobURL.path, "--output", outURL.path, "--gemx", home.path]
            p.currentDirectoryURL = home
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            let log = Log()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                    log.add(String(line))
                    guard line.hasPrefix("PROGRESS ") else { continue }
                    let parts = line.dropFirst(9).split(separator: " ", maxSplits: 1)
                    if let f = parts.first.flatMap({ Double($0) }) { progress(f, parts.count > 1 ? String(parts[1]) : "") }
                }
            }
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                p.terminationHandler = { _ in done.resume() }
                do { try p.run() } catch { done.resume(throwing: error) }
            }
            pipe.fileHandleForReading.readabilityHandler = nil
            guard p.terminationStatus == 0, let data = try? Data(contentsOf: outURL) else {
                throw Failure.failed(log.problem ?? "GEM-X stopped with code \(p.terminationStatus).")
            }
            let out = try JSONDecoder().decode(GemX.Output.self, from: data)
            let frames = try GemX.frames(from: out, info: info, path: CameraPath(frames: recorded))
            try GemX.write(frames, to: output)
            return Result(frames: frames.count, seconds: out.seconds ?? 0, device: out.device ?? "")
        }.value
    }
}
