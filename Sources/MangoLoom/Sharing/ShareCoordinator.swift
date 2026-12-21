import AppKit
import AVFoundation
import Foundation

/// Drives "Create share link" for a recording, and the Shared Links list.
///
/// Guarantees (tested in ShareCoordinatorTests / ShareIntegrationTests):
/// - Nothing is uploaded unless the user explicitly asks for a link.
/// - The original recording is never modified, moved or deleted — sharing
///   uploads a separate web MP4 copy from the cache.
/// - A failed or cancelled upload can be retried; the retry resumes the same
///   upload (same `clientRef` → same video id and link). No duplicate links.
/// - The link is copied to the clipboard only once it's actually watchable.
@MainActor
final class ShareCoordinator: ObservableObject {
    enum Phase: Equatable {
        case idle
        case preparing(Double)     // making the web MP4 copy
        case uploading(Double)
        case ready(URL)
        case failed(String)

        var isBusy: Bool {
            switch self { case .preparing, .uploading: return true; default: return false }
        }
    }

    typealias Exporter = @Sendable (_ source: URL, _ destination: URL, _ shareLimit: Int64?,
                                     _ progress: @escaping @Sendable (Double) -> Void) async throws -> MP4ExportResult

    @Published private(set) var phases: [URL: Phase] = [:]
    @Published var serverAddress: String {
        didSet {
            defaults.set(serverAddress, forKey: Self.serverKey)
            guard oldValue != serverAddress else { return }
            if !inviteCode.isEmpty { inviteCode = "" }
            phases = [:]
            links = []
            linksError = nil
            connectionMessage = nil
            serverConfig = nil
            lastMessage = nil
        }
    }
    @Published var inviteCode: String {
        didSet { defaults.set(inviteCode, forKey: Self.inviteKey) }
    }
    @Published private(set) var links: [RemoteVideo] = []
    @Published private(set) var linksError: String?
    @Published private(set) var isLoadingLinks = false
    @Published private(set) var serverConfig: ShareServerConfig?
    @Published private(set) var connectionMessage: String?
    /// One line for the UI after a share finishes or fails.
    @Published private(set) var lastMessage: String?

    let store: ShareStore
    private let makeAPI: (URL) -> ShareAPI
    private let exporter: Exporter
    private let copyToClipboard: (String) -> Void
    private let defaults: UserDefaults
    @Published private var tasks: [URL: Task<Void, Never>] = [:]

    private var registrations: [String: Task<String, Error>] = [:]
    var hasActiveUploads: Bool { !tasks.isEmpty }
    private var baseURL: URL? { try? ShareServerAddress.validate(serverAddress) }

    /// Per-part automatic retries for transient errors (network blips, 5xx).
    var maxPartAttempts = 3
    var retryBackoff: (Int) -> UInt64 = { attempt in UInt64(attempt) * 1_500_000_000 }

    static let serverKey = "shareServerURL"
    static let inviteKey = "shareInviteCode"

    init(store: ShareStore = ShareStore(),
         defaults: UserDefaults = .standard,
         makeAPI: @escaping (URL) -> ShareAPI = { HTTPShareAPI(base: $0) },
         exporter: @escaping Exporter = { src, dst, limit, progress in
             try await MP4Exporter.export(src, to: dst, profile: .web, shareLimit: limit, progress: progress)
         },
         copyToClipboard: @escaping (String) -> Void = { s in
             NSPasteboard.general.clearContents()
             NSPasteboard.general.setString(s, forType: .string)
         }) {
        self.store = store
        self.defaults = defaults
        self.makeAPI = makeAPI
        self.exporter = exporter
        self.copyToClipboard = copyToClipboard
        serverAddress = defaults.string(forKey: Self.serverKey) ?? ""
        inviteCode = defaults.string(forKey: Self.inviteKey) ?? ""
    }

    var isConfigured: Bool { (try? ShareServerAddress.validate(serverAddress)) != nil }
    var serverHost: String { (try? ShareServerAddress.validate(serverAddress))?.host ?? "the share server" }

    /// Current state for a recording: live progress, else what we remember.
    func phase(for recording: URL) -> Phase {
        // Cache only progress and errors. A live URL can expire or be revoked.
        if let p = phases[recording] { return p }
        guard let r = record(for: recording) else { return .idle }
        switch r.status {
        case .ready:
            if r.passwordProtected == true, let s = r.url, let u = ShareServerAddress.watchURL(s), (r.expiresDate ?? .distantPast) > Date() { return .ready(u) }
            return .idle
        case .failed, .preparing, .uploading:
            return .failed(r.lastError ?? "The last upload didn't finish. Retry to continue where it stopped.")
        case .revoked, .expired:
            return .idle
        }
    }

    func record(for recording: URL) -> ShareRecord? {
        guard let baseURL else { return nil }
        return store.record(for: recording, origin: ShareServerAddress.origin(of: baseURL))
    }

    /// A clipboard action must never fall through to upload or registration.
    func copyLink(for recording: URL) {
        guard case .ready(let link) = phase(for: recording) else {
            phases[recording] = nil
            return
        }
        copyToClipboard(link.absoluteString)
        lastMessage = "Private link copied. Share the password separately."
    }

    // MARK: - Share

    /// Explicit user action. Starts (or resumes) an upload, or copies the
    /// existing link again if this recording already has a live one.
    func share(_ recording: URL, access: ShareAccess) {
        guard tasks[recording] == nil else { return }
        let address = serverAddress
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.tasks[recording] = nil }
            guard self.serverAddress == address else { return }
            await self.runShare(recording, access: access)
        }
        tasks[recording] = task
    }

    /// Await a share (tests, and the integration flow).
    func shareAndWait(_ recording: URL, access: ShareAccess) async {
        share(recording, access: access)
        await tasks[recording]?.value
    }

    func cancel(_ recording: URL) {
        tasks[recording]?.cancel()
    }

    private func runShare(_ recording: URL, access: ShareAccess) async {
        guard access.valid else { fail(recording, nil, ShareError.invalidAccess.localizedDescription); return }
        let key = recording.standardizedFileURL.path
        let base: URL
        do {
            base = try ShareServerAddress.validate(serverAddress)
        } catch {
            fail(recording, nil, error.localizedDescription)
            return
        }
        guard FileManager.default.fileExists(atPath: recording.path) else {
            fail(recording, nil, "The recording file is missing — it may have been moved or deleted.")
            return
        }
        let origin = ShareServerAddress.origin(of: base)
        let api = makeAPI(base)

        // 1. The record (and its clientRef) exists before any network call.
        var rec: ShareRecord
        if let existing = record(for: recording),
           existing.status != .revoked, existing.status != .expired {
            rec = existing
            if case .ready = phase(for: recording) {
                copyLink(for: recording)
                return
            }
        } else {
            rec = ShareRecord(recordingPath: key, serverOrigin: origin, clientRef: UUID().uuidString, status: .preparing)
        }
        rec.ttlSeconds = access.ttlSeconds
        rec.status = .preparing
        rec.lastError = nil
        store.save(rec)
        phases[recording] = .preparing(0)
        lastMessage = nil

        do {
            let config = try await api.config()
            guard config.privateLinks == true else { throw ShareError.outdatedServer }
            guard Double(access.ttlSeconds) <= config.linkTtlDays * 86_400 else {
                throw ShareError.server(status: 400, code: "invalid_expiry", message: "Choose an expiry of up to \(Self.daysText(config.linkTtlDays)).")
            }
            try Task.checkCancellation()
            let token = try await ensureToken(api: api, origin: origin)

            // 2. The web MP4 copy (reused across retries so parts line up).
            let upload = store.cachedUpload(for: rec.clientRef)
            var restart = false
            if !(FileManager.default.fileExists(atPath: upload.path) && MP4Exporter.isMP4Container(upload)) {
                restart = rec.uploadStarted        // new bytes → don't mix with old parts
                _ = try await exporter(recording, upload, config.maxUploadBytes) { [weak self] p in
                    Task { @MainActor in self?.setPhase(recording, .preparing(p)) }
                }
            }
            try Task.checkCancellation()
            let size = MP4Exporter.fileSize(upload)
            if size > config.maxUploadBytes {
                store.removeCachedUpload(for: rec.clientRef)
                throw MP4ExportError.tooLargeToShare(bytes: size, limit: config.maxUploadBytes)
            }
            let duration = (try? await AVURLAsset(url: upload).load(.duration))?.seconds
            let title = recording.deletingPathExtension().lastPathComponent

            // 3. Create (idempotent) — returns the same video on every retry.
            var video: RemoteVideo
            do {
                video = try await api.createVideo(token: token, clientRef: rec.clientRef, title: title, sizeBytes: size,
                                                  durationSeconds: duration, restart: restart,
                                                  proof: try await access.proof(for: rec.clientRef), ttlSeconds: access.ttlSeconds)
            } catch let e as ShareError where e.code == "link_gone" {
                // That link was revoked/expired elsewhere: this is a new share.
                let oldUpload = upload
                rec.clientRef = UUID().uuidString
                rec.videoID = nil; rec.url = nil; rec.uploadStarted = false
                store.save(rec)
                try? FileManager.default.moveItem(at: oldUpload, to: store.cachedUpload(for: rec.clientRef))
                video = try await api.createVideo(token: token, clientRef: rec.clientRef, title: title, sizeBytes: size,
                                                  durationSeconds: duration, restart: false,
                                                  proof: try await access.proof(for: rec.clientRef), ttlSeconds: access.ttlSeconds)
            }
            guard video.passwordProtected == true, video.ttlSeconds == access.ttlSeconds,
                  video.clientRef == rec.clientRef, !video.id.isEmpty,
                  video.status == "ready" || video.status == "uploading" else { throw ShareError.invalidResponse }
            rec.videoID = video.id
            rec.url = video.url
            rec.status = .uploading
            rec.uploadStarted = true
            store.save(rec)

            // 4. Upload only what the server doesn't have yet.
            if video.status != "ready" {
                try await uploadMissingParts(api: api, token: token, video: video,
                                             file: store.cachedUpload(for: rec.clientRef), recording: recording)
                try Task.checkCancellation()
                video = try await api.complete(token: token, videoID: video.id)
            }
            guard video.passwordProtected == true, video.ttlSeconds == access.ttlSeconds,
                  video.status == "ready", video.id == rec.videoID,
                  video.clientRef == rec.clientRef, video.watchURL != nil else { throw ShareError.invalidResponse }

            // 5. Done: copy the link, forget the temporary copy.
            rec.passwordProtected = true
            rec.status = .ready
            rec.url = video.url
            rec.expiresAt = video.expiresAt
            store.save(rec)
            store.removeCachedUpload(for: rec.clientRef)
            copyToClipboard(video.url)
            phases[recording] = nil
            let exp = video.expiresDate.map { " until \(Self.dateText($0))" } ?? ""
            lastMessage = "Private link copied. Available\(exp). Share the password separately."
            Log.write("SHARE ready — \(recording.lastPathComponent) video=\(video.id) size=\(size / 1_000_000) MB")
            Task { await refreshLinks() }
        } catch is CancellationError {
            fail(recording, rec, "Upload paused. Retry to continue where it stopped.")
        } catch MP4ExportError.cancelled {
            fail(recording, rec, "Upload paused. Retry to continue where it stopped.")
        } catch {
            fail(recording, rec, error.localizedDescription)
            Log.write("SHARE failed — \(recording.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func uploadMissingParts(api: ShareAPI, token: String, video: RemoteVideo, file: URL, recording: URL) async throws {
        let size = video.sizeBytes, partSize = video.partSizeBytes
        guard Self.validParts(size: size, localSize: MP4Exporter.fileSize(file), partSize: partSize,
                              count: video.partCount, received: video.receivedParts ?? []) else {
            throw ShareError.invalidResponse
        }
        let have = Set(video.receivedParts ?? [])
        var done: Int64 = 0
        for n in have { done += Self.partLength(n, size: size, partSize: partSize, count: video.partCount) }
        setPhase(recording, .uploading(Double(done) / Double(max(1, size))))

        for n in 1 ... video.partCount where !have.contains(n) {
            try Task.checkCancellation()
            let length = Self.partLength(n, size: size, partSize: partSize, count: video.partCount)
            let offset = Int64(n - 1) * partSize
            let data = try await Task.detached { try Self.readPart(file, offset: offset, length: length) }.value
            let doneSoFar = done
            var attempt = 0
            while true {
                attempt += 1
                do {
                    try await api.uploadPart(token: token, videoID: video.id, partNumber: n, data: data) { [weak self] sent in
                        let p = Double(doneSoFar + min(sent, length)) / Double(max(1, size))
                        Task { @MainActor in self?.setPhase(recording, .uploading(min(0.999, p))) }
                    }
                    break
                } catch let e as ShareError where e.isTransient && attempt < maxPartAttempts {
                    Log.write("SHARE part \(n) attempt \(attempt) failed (\(e.localizedDescription)) — retrying")
                    try await Task.sleep(nanoseconds: retryBackoff(attempt))
                }
            }
            done += length
            setPhase(recording, .uploading(Double(done) / Double(max(1, size))))
        }
    }

    // Validate all server-provided offsets before constructing ranges or
    // seeking the file. The division form avoids overflow for large sizes.
    nonisolated static func validParts(size: Int64, localSize: Int64, partSize: Int64,
                                       count: Int, received: [Int]) -> Bool {
        guard size == localSize, size > 0, partSize > 0, (1...10_000).contains(count),
              (size - 1) / partSize + 1 == Int64(count) else { return false }
        return received.allSatisfy { (1...count).contains($0) }
    }

    nonisolated static func partLength(_ n: Int, size: Int64, partSize: Int64, count: Int) -> Int64 {
        n < count ? partSize : size - partSize * Int64(count - 1)
    }

    nonisolated static func readPart(_ url: URL, offset: Int64, length: Int64) throws -> Data {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        let data = try fh.read(upToCount: Int(length)) ?? Data()
        guard data.count == Int(length) else {
            throw ShareError.server(status: 0, code: "local_read", message: "The upload copy changed while uploading. Retry to start the upload again.")
        }
        return data
    }

    private func ensureToken(api: ShareAPI, origin: String) async throws -> String {
        if let t = store.token(for: origin) { return t }
        // Concurrent first uploads must share a single uploader identity.
        if let pending = registrations[origin] { return try await pending.value }
        let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let pending = Task {
            let token = try await api.register(code: code)
            store.setToken(token, for: origin)
            return token
        }
        registrations[origin] = pending
        defer { registrations[origin] = nil }
        do {
            return try await pending.value
        } catch let e as ShareError where e.code == "bad_code" || e.code == "registration_closed" {
            throw ShareError.server(status: e.status ?? 403, code: e.code ?? "bad_code",
                                    message: e.code == "bad_code"
                                        ? "This share server needs an invite code. Enter it in Settings ▸ Sharing."
                                        : "This share server isn't accepting new apps.")
        }
    }

    private func setPhase(_ recording: URL, _ p: Phase) {
        // Ignore late progress callbacks after the share finished/failed.
        guard phases[recording]?.isBusy == true else { return }
        phases[recording] = p
    }

    /// Show the failure and remember it — the record (and its clientRef) stays,
    /// so Retry resumes the same upload. The recording itself is untouched.
    private func fail(_ recording: URL, _ rec: ShareRecord?, _ message: String) {
        phases[recording] = .failed(message)
        lastMessage = message
        if var rec {
            rec.status = .failed
            rec.lastError = message
            store.save(rec)
        }
    }

    // MARK: - Shared Links

    func refreshLinks() async {
        guard let base = try? ShareServerAddress.validate(serverAddress) else {
            links = []; linksError = nil; return
        }
        let origin = ShareServerAddress.origin(of: base)
        guard let token = store.token(for: origin) else {
            links = []; linksError = nil; return     // nothing shared from this Mac yet
        }
        isLoadingLinks = true
        defer { isLoadingLinks = false }
        do {
            let fetched = try await makeAPI(base).list(token: token)
            guard baseURL == base else { return }
            links = fetched
            linksError = nil
            for v in links where v.status == "revoked" || v.status == "expired" {
                store.update(videoID: v.id, origin: origin, status: v.status == "revoked" ? .revoked : .expired)
                for url in phases.keys where record(for: url)?.videoID == v.id { phases[url] = nil }
            }
        } catch {
            linksError = error.localizedDescription
        }
    }

    /// Revoke a link: the server deletes the video file and the link stops
    /// working immediately. The recording on this Mac is not touched.
    @discardableResult
    func revoke(videoID: String) async -> Bool {
        guard let base = try? ShareServerAddress.validate(serverAddress),
              let token = store.token(for: ShareServerAddress.origin(of: base)) else { return false }
        do {
            _ = try await makeAPI(base).revoke(token: token, videoID: videoID)
            store.update(videoID: videoID, origin: ShareServerAddress.origin(of: base), status: .revoked)
            guard baseURL == base else { return true }
            for url in phases.keys where record(for: url)?.videoID == videoID { phases[url] = nil }
            lastMessage = "Link revoked. The uploaded copy was deleted; your recording is still on this Mac."
            await refreshLinks()
            return true
        } catch {
            linksError = error.localizedDescription
            return false
        }
    }

    func revokeLink(for recording: URL) async {
        guard let id = record(for: recording)?.videoID else { return }
        if await revoke(videoID: id) { phases[recording] = nil }
    }

    /// Settings ▸ Sharing ▸ Test connection.
    func testConnection() async {
        connectionMessage = nil
        serverConfig = nil
        do {
            let base = try ShareServerAddress.validate(serverAddress)
            let c = try await makeAPI(base).config()
            guard baseURL == base else { return }
            guard c.privateLinks == true else { throw ShareError.outdatedServer }
            serverConfig = c
            let mb = c.maxUploadBytes / 1_000_000
            connectionMessage = "Connected. Up to \(mb) MB per video, links last up to \(Self.daysText(c.linkTtlDays)), up to \(c.maxVideosPerUploader) live links."
        } catch {
            connectionMessage = error.localizedDescription
        }
    }

    static func dateText(_ d: Date) -> String {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
        return f.string(from: d)
    }

    static func daysText(_ days: Double) -> String {
        days >= 1 ? String(format: "%.0f days", days) : String(format: "%.0f seconds", days * 86_400)
    }
}
