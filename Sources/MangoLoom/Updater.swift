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

    /// (info) — a newer version is available.
    var onUpdateAvailable: ((UpdateInfo) -> Void)?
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
                let (data, _) = try await URLSession.shared.data(for: req)
                let release = try JSONDecoder().decode(GHRelease.self, from: data)
                guard let build = Self.buildNumber(from: release.tag_name),
                      let dmg = release.assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") }) else {
                    if userInitiated { onUpToDate?() }
                    return
                }
                if build > currentBuild {
                    onUpdateAvailable?(UpdateInfo(version: Self.versionString(from: release.tag_name),
                                                 build: build, url: dmg.browser_download_url, notes: release.body))
                } else if userInitiated {
                    onUpToDate?()
                }
            } catch {
                if userInitiated { onStatus?("Update check failed: \(error.localizedDescription)") }
            }
        }
    }

    /// Parse "v1.2-b3" → build 3.
    static func buildNumber(from tag: String) -> Int? {
        guard let r = tag.range(of: "-b") else { return nil }
        return Int(tag[r.upperBound...].prefix(while: { $0.isNumber }))
    }
    /// Parse "v1.2-b3" → "1.2".
    static func versionString(from tag: String) -> String {
        var s = tag
        if s.hasPrefix("v") { s.removeFirst() }
        if let r = s.range(of: "-b") { s = String(s[..<r.lowerBound]) }
        return s
    }

    func install(_ info: UpdateInfo) {
        Task { await performInstall(info) }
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
            let (tmp, _) = try await URLSession.shared.download(from: url)
            let dmg = FileManager.default.temporaryDirectory.appendingPathComponent("MangoLoomUpdate.dmg")
            try? FileManager.default.removeItem(at: dmg)
            try FileManager.default.moveItem(at: tmp, to: dmg)

            onStatus?("Verifying…")
            let staged = try Self.extractApp(fromDMG: dmg)
            guard Self.verifyTeam(staged) else { throw UpdateError.untrusted }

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
            .appendingPathComponent("MangoLoomUpdate.app")
        try? FileManager.default.removeItem(at: staged)
        guard run("/usr/bin/ditto", [app.path, staged.path]) == 0 else { throw UpdateError.noApp }
        return staged
    }

    /// Confirm the staged app is code-signed by our Team ID before installing.
    nonisolated static func verifyTeam(_ app: URL) -> Bool {
        let out = capture("/usr/bin/codesign", ["-dv", "--verbose=4", app.path])
        guard out.contains("TeamIdentifier=\(teamID)") else { return false }
        return run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) == 0
    }

    /// Write + launch a detached script that waits for us to quit, swaps the
    /// bundle, and relaunches the new version.
    nonisolated static func scheduleSwap(stagedApp: URL, dest: URL) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("mlupd-swap.sh")
        let body = """
        #!/bin/bash
        PID="\(pid)"
        SRC="\(stagedApp.path)"
        DEST="\(dest.path)"
        while kill -0 "$PID" 2>/dev/null; do sleep 0.3; done
        sleep 0.4
        # Never leave the user app-less: if removing the old bundle fails
        # (e.g. App Management denies /Applications), relaunch the OLD app
        # and surface the failure in the log instead of dying silently.
        if ! rm -rf "$DEST" 2>>/tmp/mangoloom-update.log; then
            echo "UPDATE FAILED: cannot remove $DEST (App Management? ownership?)" >>/tmp/mangoloom-update.log
            /usr/bin/open "$DEST"
            exit 1
        fi
        if ! /usr/bin/ditto "$SRC" "$DEST"; then
            echo "UPDATE FAILED: ditto $SRC -> $DEST" >>/tmp/mangoloom-update.log
            exit 1
        fi
        /usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null
        /usr/bin/open "$DEST"
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        // Launch fully detached so it survives our termination.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "nohup bash \"\(script.path)\" >/tmp/mangoloom-update.log 2>&1 &"]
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
