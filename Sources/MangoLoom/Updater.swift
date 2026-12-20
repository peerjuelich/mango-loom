import AppKit
import Foundation

struct UpdateInfo: Decodable {
    let version: String          // marketing version, e.g. "1.1"
    let build: Int               // numeric build used for comparison
    let url: String              // DMG download URL
    let notes: String?
}

/// Lightweight self-updater: fetches a JSON manifest, and if a newer build is
/// available downloads the DMG, verifies its code signature (same Team ID),
/// swaps the app bundle in place and relaunches.
@MainActor
final class Updater {
    // GitHub Releases API reflects new releases promptly (unlike raw.githubusercontent,
    // which is CDN-cached for minutes and ignores cache-busting query strings).
    static let releasesURL = URL(string:
        "https://api.github.com/repos/peerjuelich/mango-loom-updates/releases/latest")!
    nonisolated static let teamID = "W4JHX7B3U2"

    private struct GHRelease: Decodable { let tag_name: String; let body: String?; let assets: [GHAsset] }
    private struct GHAsset: Decodable { let name: String; let browser_download_url: String }

    /// A menu request should get a reply even when another app is active.
    var onUpdateAvailable: ((UpdateInfo, Bool) -> Void)?
    /// (message) — progress / result text.
    var onStatus: ((String) -> Void)?
    /// user-initiated check found nothing newer.
    var onUpToDate: (() -> Void)?

    var currentBuild: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
    }
    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    func check(userInitiated: Bool) {
        Task {
            do {
                var req = URLRequest(url: Self.releasesURL)
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                req.timeoutInterval = 15
                let (data, response) = try await URLSession.shared.data(for: req)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let info = try Self.releaseInfo(data)
                if info.build > currentBuild {
                    onUpdateAvailable?(info, userInitiated)
                } else if userInitiated {
                    onUpToDate?()
                }
            } catch {
                if userInitiated { onStatus?("Update check failed: \(error.localizedDescription)") }
            }
        }
    }

    static func releaseInfo(_ data: Data) throws -> UpdateInfo {
        let release = try JSONDecoder().decode(GHRelease.self, from: data)
        guard let build = buildNumber(from: release.tag_name),
              let dmg = release.assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") }),
              let url = URL(string: dmg.browser_download_url), url.scheme == "https", url.host == "github.com",
              url.path.hasPrefix("/peerjuelich/mango-loom-updates/releases/download/\(release.tag_name)/")
        else { throw URLError(.badServerResponse) }
        return UpdateInfo(version: versionString(from: release.tag_name), build: build,
                          url: dmg.browser_download_url, notes: release.body)
    }

    /// Parse "v1.2-b3" → build 3.
    static func buildNumber(from tag: String) -> Int? {
        guard tag.range(of: #"^v[0-9]+(\.[0-9]+)*-b[0-9]+$"#, options: .regularExpression) != nil,
              let r = tag.range(of: "-b") else { return nil }
        return Int(tag[r.upperBound...])
    }
    /// Parse "v1.2-b3" → "1.2".
    static func versionString(from tag: String) -> String {
        var s = tag
        if s.hasPrefix("v") { s.removeFirst() }
        if let r = s.range(of: "-b") { s = String(s[..<r.lowerBound]) }
        return s
    }

    private(set) var installing = false
    var canInstall: () -> Bool = { true }

    func install(_ info: UpdateInfo) {
        guard !installing, canInstall() else { return }
        installing = true
        Task {
            defer { installing = false }
            await performInstall(info)
        }
    }

    // MARK: Install pipeline

    private enum UpdateError: LocalizedError {
        case badURL, noApp, untrusted
        var errorDescription: String? {
            switch self {
            case .badURL:    return "Invalid download URL."
            case .noApp:     return "No app found in the downloaded disk image."
            case .untrusted: return "The downloaded app isn't signed by Mango Loom."
            }
        }
    }

    private func performInstall(_ info: UpdateInfo) async {
        do {
            guard let url = URL(string: info.url) else { throw UpdateError.badURL }
            onStatus?("Downloading \(info.version)…")
            let (tmp, response) = try await URLSession.shared.download(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let dmg = FileManager.default.temporaryDirectory.appendingPathComponent("MangoLoom-\(UUID()).dmg")
            defer { try? FileManager.default.removeItem(at: dmg) }
            try FileManager.default.moveItem(at: tmp, to: dmg)

            onStatus?("Verifying…")
            let staged = try Self.extractApp(fromDMG: dmg)
            guard Self.verifyTeam(staged) else {
                try? FileManager.default.removeItem(at: staged)
                throw UpdateError.untrusted
            }
            guard canInstall() else {
                try? FileManager.default.removeItem(at: staged)
                onStatus?("Update paused. Check again after your work finishes.")
                return
            }

            onStatus?("Installing… the app will relaunch")
            try Self.scheduleSwap(stagedApp: staged, dest: Bundle.main.bundleURL)
            NSApp.terminate(nil)
        } catch {
            onStatus?("Update failed: \(error.localizedDescription)")
        }
    }

    /// Mount the DMG, copy the .app to a temp staging dir, detach. Returns staged path.
    nonisolated static func extractApp(fromDMG dmg: URL) throws -> URL {
        let mount = FileManager.default.temporaryDirectory
            .appendingPathComponent("mlupd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        guard run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-noautoopen",
                                      "-mountpoint", mount.path]) == 0 else { throw UpdateError.noApp }
        defer { run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }

        let apps = (try? FileManager.default.contentsOfDirectory(at: mount,
            includingPropertiesForKeys: nil)) ?? []
        guard let app = apps.first(where: { $0.pathExtension == "app" }) else { throw UpdateError.noApp }

        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("MangoLoomUpdate-\(UUID()).app")
        guard run("/usr/bin/ditto", [app.path, staged.path]) == 0 else { throw UpdateError.noApp }
        return staged
    }

    /// Confirm the staged app is code-signed by our Team ID before installing.
    nonisolated static func verifyTeam(_ app: URL) -> Bool {
        let out = capture("/usr/bin/codesign", ["-dv", "--verbose=4", app.path])
        let lines = out.components(separatedBy: .newlines)
        guard lines.contains("TeamIdentifier=\(teamID)"),
              lines.contains("Identifier=com.mangoloom.recorder") else { return false }
        return run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) == 0
    }

    /// All paths are passed as arguments. Prepare a complete copy beside the
    /// destination before moving the old bundle, and roll back a failed rename.
    nonisolated static let swapCommands = """
    set -eu
    SRC="$1"
    DEST="$2"
    STAGE="$(/usr/bin/mktemp -d "$(dirname "$DEST")/.mango-update.XXXXXXXX")"
    if ! /usr/bin/ditto "$SRC" "$STAGE/new.app"; then
        /bin/rm -rf "$STAGE"
        exit 1
    fi
    /bin/mv "$DEST" "$STAGE/previous.app"
    if ! /bin/mv "$STAGE/new.app" "$DEST"; then
        /bin/mv "$STAGE/previous.app" "$DEST"
        exit 1
    fi
    /bin/rm -rf "$STAGE/previous.app"
    /bin/rmdir "$STAGE"
    """

    nonisolated static func scheduleSwap(stagedApp: URL, dest: URL) throws {
        guard dest.pathExtension == "app", stagedApp != dest else { throw UpdateError.noApp }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        let script = """
        while kill -0 "$3" 2>/dev/null; do sleep 0.3; done
        (
        \(swapCommands)
        )
        if [ "$?" = 0 ]; then /bin/rm -rf "$1"; fi
        /usr/bin/open "$2"
        """
        p.arguments = ["-c", script, "mango-update", stagedApp.path, dest.path,
                       String(ProcessInfo.processInfo.processIdentifier)]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }

    // MARK: Process helpers

    @discardableResult
    nonisolated private static func run(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    nonisolated private static func capture(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
