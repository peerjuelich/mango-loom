import Foundation

/// What the app remembers about a recording it has shared (or tried to).
/// Saved *before* any network call, so a retry after a crash, quit or failed
/// upload reuses the same `clientRef` — and therefore the same link.
struct ShareRecord: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable { case preparing, uploading, ready, failed, revoked, expired }

    var recordingPath: String
    var serverOrigin: String
    var clientRef: String
    var videoID: String?
    var url: String?
    var status: Status
    var expiresAt: String?
    var passwordProtected: Bool?
    var ttlSeconds: Int?
    var lastError: String?
    /// True once any part may have reached the server — a re-encoded file must
    /// then restart the upload instead of resuming it.
    var uploadStarted: Bool = false
    var updatedAt: Date = Date()

    var expiresDate: Date? { expiresAt.flatMap { ISO8601DateFormatter.withFraction.date(from: $0) } }
}

/// Small JSON stores under ~/Library/Application Support/Mango Loom/Sharing.
/// The upload token is stored in a file only this user can read (0600); it
/// lets this Mac manage (list/revoke) the links it created and nothing else.
final class ShareStore: @unchecked Sendable {
    let directory: URL
    let cacheDirectory: URL
    private let lock = NSLock()
    private var records: [String: ShareRecord]
    private var tokens: [String: String]

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Mango Loom/Sharing", isDirectory: true)
    }

    static var defaultCacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Mango Loom/Share uploads", isDirectory: true)
    }

    init(directory: URL = ShareStore.defaultDirectory, cacheDirectory: URL = ShareStore.defaultCacheDirectory) {
        self.directory = directory
        self.cacheDirectory = cacheDirectory
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        // Re-key older, path-only records without losing retry IDs.
        let saved = Self.load([String: ShareRecord].self, directory.appendingPathComponent("shares.json")) ?? [:]
        records = [:]
        for r in saved.values {
            records[Self.key(r.recordingPath, r.serverOrigin)] = r
        }
        tokens = Self.load([String: String].self, directory.appendingPathComponent("credentials.json")) ?? [:]
    }

    // MARK: records

    private static func key(_ path: String, _ origin: String) -> String {
        origin + "\u{0}" + path
    }

    func record(for recording: URL, origin: String) -> ShareRecord? {
        lock.lock(); defer { lock.unlock() }
        return records[Self.key(recording.standardizedFileURL.path, origin)]
    }

    func save(_ r: ShareRecord) {
        lock.lock()
        var r = r
        r.updatedAt = Date()
        records[Self.key(r.recordingPath, r.serverOrigin)] = r
        let snapshot = records
        lock.unlock()
        Self.write(snapshot, to: directory.appendingPathComponent("shares.json"), mode: 0o600)
    }

    func allRecords() -> [ShareRecord] {
        lock.lock(); defer { lock.unlock() }
        return Array(records.values)
    }

    /// Mark the local record for a server video (e.g. after revoking it from
    /// the Shared Links list).
    func update(videoID: String, origin: String, status: ShareRecord.Status) {
        lock.lock()
        guard let key = records.first(where: { $0.value.videoID == videoID && $0.value.serverOrigin == origin })?.key else { lock.unlock(); return }
        records[key]?.status = status
        records[key]?.updatedAt = Date()
        let snapshot = records
        lock.unlock()
        Self.write(snapshot, to: directory.appendingPathComponent("shares.json"), mode: 0o600)
    }

    // MARK: credentials

    func token(for origin: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return tokens[origin]
    }

    func setToken(_ token: String?, for origin: String) {
        lock.lock()
        tokens[origin] = token
        let snapshot = tokens
        lock.unlock()
        Self.write(snapshot, to: directory.appendingPathComponent("credentials.json"), mode: 0o600)
    }

    // MARK: upload cache (the web MP4 copy, kept only until the link is ready)

    func cachedUpload(for clientRef: String) -> URL {
        cacheDirectory.appendingPathComponent("\(clientRef).mp4")
    }

    func removeCachedUpload(for clientRef: String) {
        try? FileManager.default.removeItem(at: cachedUpload(for: clientRef))
    }

    // MARK: io

    private static func load<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func write<T: Encodable>(_ value: T, to url: URL, mode: Int) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(value) else { return }
        do {
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        } catch {
            Log.write("SHARE store write failed: \(error.localizedDescription)")
        }
    }
}
