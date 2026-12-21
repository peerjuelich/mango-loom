import Foundation
import AppKit

/// Local event log used by Settings → Report.
enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("mangoloom.log")

    private static let lock = NSLock()
    private static let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()

    static func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "\(stamp.string(from: Date()))  \(message)"
        if let data = (line + "\n").data(using: .utf8) {
            if let fh = try? FileHandle(forWritingTo: url) {
                fh.seekToEndOfFile(); fh.write(data); try? fh.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// A one-line banner written at launch so every session is identifiable
    /// (build, macOS, displays) — critical when a recording is lost.
    static func session() {
        rotateIfNeeded()
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let screens = NSScreen.screens.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" }.joined(separator: ",")
        write("──────── SESSION START · Mango Loom \(v) (\(b)) · \(os) · screens=[\(screens)] ────────")
    }

    /// Keep ~/mangoloom.log from growing forever: past ~5 MB, keep only the tail.
    private static func rotateIfNeeded() {
        let maxBytes = 5_000_000, keepBytes = 500_000
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              size > maxBytes,
              let data = try? Data(contentsOf: url) else { return }
        try? data.suffix(keepBytes).write(to: url)
    }
}
