import AppKit
import Foundation
import Observation
import Security

/// Keeps Effigy up to date from GitHub Releases (github.com/swarren1214/effigy).
///
/// Checks the latest release a few seconds after launch and every six hours (Settings →
/// General → Updates turns that off; Effigy → Check for Updates… always works). A newer
/// release's `Effigy-<version>.zip` is downloaded in the background, unpacked and checked:
/// same bundle ID, the version the release says, and signed by the same certificate as the
/// running app. Then "Relaunch to Update" swaps the app in place and opens the new one.
/// Publish releases with scripts/release.command.
@MainActor
@Observable
final class Updater {
    static let repository = "swarren1214/effigy"

    struct Release: Equatable, Sendable {
        var version: String
        var notes: String
        var asset: URL
        var page: URL
    }

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case downloading(Release)
        case ready(Release)
        case installing
        case failed(String)
    }

    var phase: Phase = .idle
    var lastChecked: Date?

    var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"
    }

    var readyRelease: Release? {
        if case .ready(let r) = phase { return r }
        return nil
    }

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var stagedApp: URL?

    func start(model: AppModel) {
        self.model = model
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            await self?.automaticCheck()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.automaticCheck() }
        }
    }

    private func automaticCheck() async {
        guard model?.settings.autoUpdate ?? false else { return }
        await check(userInitiated: false)
    }

    /// Looks for a newer release and downloads it. `userInitiated` reports "up to date" and
    /// problems; automatic checks stay quiet unless there's an update.
    func check(userInitiated: Bool) async {
        switch phase {
        case .checking, .downloading, .installing:
            return
        case .ready(let r):
            if userInitiated { announce(r) }
            return
        default:
            break
        }
        phase = .checking
        do {
            let latest = try await Self.latestRelease()
            lastChecked = Date()
            guard let latest, Self.isNewer(latest.version, than: currentVersion) else {
                phase = .upToDate
                if userInitiated { model?.notify(.success, "Effigy is up to date", "You have version \(currentVersion), the latest.") }
                return
            }
            try await download(latest)
        } catch {
            phase = .failed(error.localizedDescription)
            if userInitiated { model?.notify(.warning, "Couldn't update Effigy", error.localizedDescription) }
        }
    }

    private func download(_ release: Release) async throws {
        phase = .downloading(release)
        let (temp, response) = try await URLSession.shared.download(from: release.asset)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.download }
        let folder = Self.updatesFolder.appendingPathComponent(release.version, isDirectory: true)
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let zip = folder.appendingPathComponent("Effigy.zip")
        try fm.moveItem(at: temp, to: zip)
        let expected = release.version
        let app = try await Task.detached(priority: .utility) { () throws -> URL in
            try Self.unzip(zip, into: folder)
            try? FileManager.default.removeItem(at: zip)
            let app = folder.appendingPathComponent("Effigy.app")
            try Self.verify(app, version: expected)
            return app
        }.value
        stagedApp = app
        phase = .ready(release)
        announce(release)
    }

    private func announce(_ r: Release) {
        model?.notify(.info, "Effigy \(r.version) is ready", "Relaunch to finish updating. Your sessions and settings are kept.",
                      action: .installUpdate)
    }

    /// Replaces the running app with the downloaded one and opens it. A small shell script
    /// waits for this process to quit, swaps the bundles (putting the old one back if the swap
    /// fails) and relaunches.
    func installAndRelaunch() {
        guard case .ready = phase, let staged = stagedApp else { return }
        if model?.recordingTake != nil {
            model?.notify(.warning, "Stop recording first", "Effigy updates once the take is saved.")
            return
        }
        let target = Bundle.main.bundleURL
        guard FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path) else {
            model?.notify(.error, "Couldn't update Effigy",
                          "This user can't write to \(target.deletingLastPathComponent().path). Install the update from the release page instead.")
            return
        }
        let script = """
        while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
        rm -rf "$OLD.previous"
        if mv "$OLD" "$OLD.previous"; then
          if mv "$NEW" "$OLD"; then rm -rf "$OLD.previous"; else mv "$OLD.previous" "$OLD"; fi
        fi
        open "$OLD"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        p.environment = ["PID": String(ProcessInfo.processInfo.processIdentifier), "OLD": target.path,
                         "NEW": staged.path, "PATH": "/usr/bin:/bin"]
        do {
            try p.run()
        } catch {
            model?.notify(.error, "Couldn't update Effigy", error.localizedDescription)
            return
        }
        phase = .installing
        NSApp.terminate(nil)
    }

    func openReleasePage() {
        let url: URL
        switch phase {
        case .ready(let r), .downloading(let r): url = r.page
        default: url = URL(string: "https://github.com/\(Self.repository)/releases")!
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: GitHub

    enum UpdateError: LocalizedError {
        case github(Int)
        case noAsset
        case download
        case unzip
        case wrongApp(String)
        var errorDescription: String? {
            switch self {
            case .github(let code): return "GitHub answered with an error (\(code))."
            case .noAsset: return "The latest release has no Effigy zip attached."
            case .download: return "The download didn't finish."
            case .unzip: return "The download couldn't be unpacked."
            case .wrongApp(let why): return "The downloaded app was rejected: \(why)."
            }
        }
    }

    nonisolated static func latestRelease() async throws -> Release? {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Effigy", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return nil }   // no releases yet
        guard status == 200 else { throw UpdateError.github(status) }

        struct Asset: Decodable { var name: String; var browser_download_url: URL }
        struct GitHubRelease: Decodable {
            var tag_name: String
            var body: String?
            var html_url: URL
            var draft: Bool?
            var prerelease: Bool?
            var assets: [Asset]
        }
        let r = try JSONDecoder().decode(GitHubRelease.self, from: data)
        guard r.draft != true, r.prerelease != true else { return nil }
        guard let asset = r.assets.first(where: { $0.name.hasPrefix("Effigy-") && $0.name.hasSuffix(".zip") }) else {
            throw UpdateError.noAsset
        }
        let version = r.tag_name.hasPrefix("v") ? String(r.tag_name.dropFirst()) : r.tag_name
        return Release(version: version, notes: r.body ?? "", asset: asset.browser_download_url, page: r.html_url)
    }

    /// "1.10" is newer than "1.9"; missing parts count as 0.
    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    // MARK: Files

    nonisolated static var updatesFolder: URL {
        URL.cachesDirectory.appendingPathComponent("com.hearthapps.effigy/Updates", isDirectory: true)
    }

    nonisolated static func unzip(_ zip: URL, into folder: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zip.path, folder.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw UpdateError.unzip }
    }

    /// Same bundle ID, the expected version, and a valid signature from the same certificate as
    /// this copy of Effigy (its designated requirement).
    nonisolated static func verify(_ app: URL, version: String) throws {
        guard let bundle = Bundle(url: app) else { throw UpdateError.wrongApp("it isn't an app") }
        guard bundle.bundleIdentifier == Bundle.main.bundleIdentifier else { throw UpdateError.wrongApp("it isn't Effigy") }
        let v = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard v == version else { throw UpdateError.wrongApp("it says it's version \(v ?? "unknown"), not \(version)") }

        var me: SecCode?
        var meStatic: SecStaticCode?
        var requirement: SecRequirement?
        var downloaded: SecStaticCode?
        guard SecCodeCopySelf(SecCSFlags(), &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, SecCSFlags(), &meStatic) == errSecSuccess, let meStatic,
              SecCodeCopyDesignatedRequirement(meStatic, SecCSFlags(), &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(app as CFURL, SecCSFlags(), &downloaded) == errSecSuccess, let downloaded else {
            throw UpdateError.wrongApp("its signature couldn't be read")
        }
        let status = SecStaticCodeCheckValidity(downloaded, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement)
        guard status == errSecSuccess else {
            throw UpdateError.wrongApp("it isn't signed by the same developer as this copy (\(status))")
        }
    }
}
