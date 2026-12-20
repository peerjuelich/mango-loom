import Foundation
import AppKit

/// Append-only file logger at ~/mangoloom.log plus an in-memory feed the app can
/// show live and export ("Send log"). Thread-safe; callable from any queue.
enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("mangoloom.log")

    private static let lock = NSLock()
    private static var ring: [String] = []
    private static let ringMax = 800

    /// Notified (on the main queue) whenever a line is added, so a live view can refresh.
    nonisolated(unsafe) static var onLine: (() -> Void)?

    private static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()

    static func write(_ message: String) {
        let line = "\(stamp.string(from: Date()))  \(message)"
        lock.lock()
        ring.append(line)
        if ring.count > ringMax { ring.removeFirst(ring.count - ringMax) }
        lock.unlock()
        if let data = (line + "\n").data(using: .utf8) {
            if let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile(); fh.write(data); try? fh.close()
            } else {
                try? data.write(to: url)
            }
        }
        let cb = onLine
        if let cb { DispatchQueue.main.async { cb() } }
    }

    /// The most recent lines, newest last (for an in-app feed).
    static func recent(_ n: Int = 300) -> String {
        lock.lock(); defer { lock.unlock() }
        return ring.suffix(n).joined(separator: "\n")
    }

    /// A one-line banner written at launch so every session is identifiable
    /// (build, macOS, displays) — critical when a recording is lost.
    static func session() {
        rotateIfNeeded()
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let screens = NSScreen.screens.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" }.joined(separator: ",")
        write("──────── SESSION START · Mango Loom \(v) (\(b)) · install=\(installID) · \(os) · screens=[\(screens)] ────────")
    }

    /// Keep ~/mangoloom.log from growing forever: past ~5 MB, keep only the tail.
    private static func rotateIfNeeded() {
        let maxBytes = 5_000_000, keepBytes = 500_000
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              size > maxBytes,
              let data = try? Data(contentsOf: url) else { return }
        try? data.suffix(keepBytes).write(to: url)
    }

    /// A random, anonymous id for this install, so submitted logs can be told
    /// apart without sending the macOS account name.
    static var installID: String {
        let key = "diagnosticsInstallID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    /// Where "Send log" uploads to, set at build time (Info.plist
    /// `MLDiagnosticsUploadURL`, from MANGO_DIAG_URL in local.env). Builds from
    /// public source have none, so the button is hidden and nothing is sent.
    static var submitURL: URL? {
        guard let s = Bundle.main.object(forInfoDictionaryKey: "MLDiagnosticsUploadURL") as? String,
              let u = URL(string: s), u.scheme == "https" else { return nil }
        return u
    }

    /// Upload the full log to the build's diagnostics endpoint, only when the
    /// user clicks "Send log". The log holds event names, build, macOS version
    /// and screen sizes — no recordings, no account name. Returns true on success.
    static func submit() async -> Bool {
        guard let target = submitURL else { return false }
        let body = (try? Data(contentsOf: url)) ?? recent(ringMax).data(using: .utf8) ?? Data()
        var req = URLRequest(url: target, timeoutInterval: 25)
        req.httpMethod = "PUT"
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd_HH.mm.ss"
        let name = "mangoloom-\(installID)-\(fmt.string(from: Date())).txt"
        req.setValue(name, forHTTPHeaderField: "Filename")
        req.setValue("Mango Loom log · install \(installID)", forHTTPHeaderField: "Title")
        req.httpBody = body
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let ok = (200..<300).contains(code)
            write(ok ? "LOG SUBMITTED as \(name)" : "LOG SUBMIT failed — HTTP \(code)")
            return ok
        } catch {
            write("LOG SUBMIT error — \(error.localizedDescription)")
            return false
        }
    }

    /// Copy the full log to ~/Downloads with a timestamp so it can be shared, and
    /// reveal it in Finder. Returns the copied file's URL.
    @discardableResult
    static func export() -> URL? {
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let dest = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads/mango-loom-log \(fmt.string(from: Date())).txt")
        do {
            try? FileManager.default.removeItem(at: dest)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.copyItem(at: url, to: dest)
            } else {
                try recent(ringMax).write(to: dest, atomically: true, encoding: .utf8)
            }
            NSWorkspace.shared.activateFileViewerSelecting([dest])
            return dest
        } catch {
            write("EXPORT log failed: \(error.localizedDescription)")
            return nil
        }
    }
}
