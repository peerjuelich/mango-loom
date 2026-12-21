import XCTest
@testable import MangoLoom

let testAccess = ShareAccess(password: "Test recording 🔐", ttlSeconds: 3600)

/// In-memory stand-in for the share server, with failure injection. Mirrors
/// the real server's contract (idempotent create on clientRef, resumable
/// parts, revoke). The real server is covered by share-server/test and by
/// ShareIntegrationTests.
actor FakeShareServer {
    struct Video { var remote: RemoteVideo; var parts: [Int: Data] = [:]; var bytes: Data? }
    var partSize: Int64 = 16 * 1024
    var maxUploadBytes: Int64 = 50_000_000
    var videos: [String: Video] = [:]
    var tokens: Set<String> = []
    var createCalls: [String] = []          // clientRefs
    var partUploads: [Int] = []             // successful part numbers, in order
    var failPart: [Int: Int] = [:]          // part → how many more times to fail
    var registerCalls = 0
    var configCalls = 0
    var privateLinks: Bool? = true
    func emulateLegacyServer() { privateLinks = nil }

    func setFailures(_ f: [Int: Int]) { failPart = f }
    func setMaxUpload(_ b: Int64) { maxUploadBytes = b }

    func config() -> ShareServerConfig {
        configCalls += 1
        return ShareServerConfig(maxUploadBytes: maxUploadBytes, partSizeBytes: partSize, linkTtlDays: 30,
                                 maxVideosPerUploader: 25, maxStorageBytesPerUploader: 1_000_000_000,
                                 registration: "open", visibility: "Password required.", retention: "30 days", privateLinks: privateLinks)
    }

    func register() -> String {
        registerCalls += 1
        let t = String(repeating: "a", count: 63) + "\(registerCalls % 10)"
        tokens.insert(t)
        return t
    }

    func auth(_ t: String) throws {
        guard tokens.contains(t) else { throw ShareError.server(status: 401, code: "unauthorized", message: "bad token") }
    }

    func create(token: String, clientRef: String, title: String, size: Int64, restart: Bool) throws -> RemoteVideo {
        try auth(token)
        createCalls.append(clientRef)
        if let (id, v) = videos.first(where: { $0.value.remote.clientRef == clientRef }) {
            if v.remote.status == "ready" { return v.remote }
            if v.remote.status == "revoked" {
                throw ShareError.server(status: 409, code: "link_gone", message: "revoked")
            }
            if restart || v.remote.sizeBytes != size {
                videos[id] = Video(remote: make(id: id, clientRef: clientRef, title: title, size: size, status: "uploading", received: []))
            } else {
                videos[id]!.remote = make(id: id, clientRef: clientRef, title: title, size: size, status: "uploading",
                                          received: videos[id]!.parts.keys.sorted())
            }
            return videos[id]!.remote
        }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let r = make(id: id, clientRef: clientRef, title: title, size: size, status: "uploading", received: [])
        videos[id] = Video(remote: r)
        return r
    }

    func put(token: String, id: String, n: Int, data: Data) throws {
        try auth(token)
        guard var v = videos[id], v.remote.status == "uploading" else {
            throw ShareError.server(status: 409, code: "not_uploading", message: "no")
        }
        if let left = failPart[n], left > 0 {
            failPart[n] = left - 1
            throw ShareError.network("The network connection was lost.")
        }
        let expected = MangoLoom.ShareCoordinator.partLength(n, size: v.remote.sizeBytes, partSize: partSize, count: v.remote.partCount)
        guard Int64(data.count) == expected else { throw ShareError.server(status: 400, code: "bad_part_size", message: "size") }
        v.parts[n] = data
        videos[id] = v
        partUploads.append(n)
    }

    func complete(token: String, id: String) throws -> RemoteVideo {
        try auth(token)
        guard var v = videos[id] else { throw ShareError.server(status: 404, code: "not_found", message: "no") }
        if v.remote.status == "ready" { return v.remote }
        guard v.parts.count == v.remote.partCount else {
            throw ShareError.server(status: 409, code: "missing_parts", message: "missing")
        }
        v.bytes = (1 ... v.remote.partCount).reduce(into: Data()) { $0.append(v.parts[$1]!) }
        v.remote = make(id: id, clientRef: v.remote.clientRef, title: v.remote.title, size: v.remote.sizeBytes, status: "ready", received: nil)
        videos[id] = v
        return v.remote
    }

    func list(token: String) throws -> [RemoteVideo] { try auth(token); return videos.values.map(\.remote) }

    func revoke(token: String, id: String) throws -> RemoteVideo {
        try auth(token)
        guard var v = videos[id] else { throw ShareError.server(status: 404, code: "not_found", message: "no") }
        v.remote = make(id: id, clientRef: v.remote.clientRef, title: "", size: v.remote.sizeBytes, status: "revoked", received: nil)
        v.bytes = nil
        videos[id] = v
        return v.remote
    }

    func storedBytes(_ id: String) -> Data? { videos[id]?.bytes }

    private func make(id: String, clientRef: String, title: String, size: Int64, status: String, received: [Int]?) -> RemoteVideo {
        RemoteVideo(id: id, clientRef: clientRef, url: "https://share.test/v/slug-\(id.prefix(8))", title: title, status: status,
                    sizeBytes: size, durationSeconds: nil, partSizeBytes: partSize,
                    partCount: Int((size + partSize - 1) / partSize),
                    createdAt: "2026-11-29T10:00:00.000Z", readyAt: nil,
                    expiresAt: "2099-12-29T10:00:00.000Z", deletedAt: nil, receivedParts: received, passwordProtected: true, ttlSeconds: 3600)
    }
}

struct FakeShareAPI: ShareAPI {
    let server: FakeShareServer
    func config() async throws -> ShareServerConfig { await server.config() }
    func register(code: String?) async throws -> String { await server.register() }
    func createVideo(token: String, clientRef: String, title: String, sizeBytes: Int64, durationSeconds: Double?, restart: Bool, proof: String, ttlSeconds: Int) async throws -> RemoteVideo {
        try await server.create(token: token, clientRef: clientRef, title: title, size: sizeBytes, restart: restart)
    }
    func uploadPart(token: String, videoID: String, partNumber: Int, data: Data, progress: @escaping @Sendable (Int64) -> Void) async throws {
        progress(Int64(data.count) / 2)
        try await server.put(token: token, id: videoID, n: partNumber, data: data)
        progress(Int64(data.count))
    }
    func complete(token: String, videoID: String) async throws -> RemoteVideo { try await server.complete(token: token, id: videoID) }
    func list(token: String) async throws -> [RemoteVideo] { try await server.list(token: token) }
    func revoke(token: String, videoID: String) async throws -> RemoteVideo { try await server.revoke(token: token, id: videoID) }
}

final class ClipboardBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func copy(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

@MainActor
final class ShareCoordinatorTests: XCTestCase {
    var dir: URL!
    var server: FakeShareServer!
    var clipboard: ClipboardBox!
    var defaults: UserDefaults!
    var apiMade = 0

    override func setUp() async throws {
        dir = makeTempDir()
        server = FakeShareServer()
        clipboard = ClipboardBox()
        let suite = "MangoLoomTests.share.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        apiMade = 0
    }

    func makeCoordinator(server address: String = "https://share.test") -> ShareCoordinator {
        let s = server!
        let clip = clipboard!
        let c = ShareCoordinator(store: ShareStore(directory: dir.appendingPathComponent("state"),
                                                   cacheDirectory: dir.appendingPathComponent("cache")),
                                 defaults: defaults,
                                 makeAPI: { [weak self] _ in self?.apiMade += 1; return FakeShareAPI(server: s) },
                                 copyToClipboard: { clip.copy($0) })
        c.serverAddress = address
        c.retryBackoff = { _ in 0 }
        return c
    }

    func recording() async throws -> URL {
        var o = SyntheticRecording.Options(); o.seconds = 2
        return try await SyntheticRecording.make(in: dir.appendingPathComponent("rec"), o)
    }

    func testPasswordAndPrivateServerRequiredBeforeRegistration() async throws {
        let file = dir.appendingPathComponent("fixture.mov")
        try Data([1]).write(to: file)
        let c = makeCoordinator()
        await c.shareAndWait(file, access: ShareAccess(password: "short", ttlSeconds: 3600))
        XCTAssertEqual(apiMade, 0)
        await server.emulateLegacyServer()
        await c.shareAndWait(file, access: testAccess)
        XCTAssertEqual(c.lastMessage, ShareError.outdatedServer.localizedDescription)
        let count = await server.registerCalls
        XCTAssertEqual(count, 0)
        XCTAssertTrue(clipboard.all.isEmpty)
    }

    func testShareUploadsWebCopyCopiesLinkAndLeavesOriginalAlone() async throws {
        let rec = try await recording()
        let before = try Data(contentsOf: rec)
        let c = makeCoordinator()
        await c.shareAndWait(rec, access: testAccess)

        guard case .ready(let link) = c.phase(for: rec) else { return XCTFail("phase: \(c.phase(for: rec))") }
        XCTAssertEqual(clipboard.all, [link.absoluteString], "link copied exactly once, when ready")
        XCTAssertEqual(try Data(contentsOf: rec), before, "original recording unchanged")
        let r = try XCTUnwrap(c.record(for: rec))
        XCTAssertEqual(r.status, .ready)
        XCTAssertTrue(r.passwordProtected == true)
        XCTAssertEqual(r.ttlSeconds, 3600)
        let storedState = try String(contentsOf: c.store.directory.appendingPathComponent("shares.json"), encoding: .utf8)
        let proof = try await testAccess.proof(for: r.clientRef)
        XCTAssertFalse(storedState.contains(testAccess.password) || storedState.contains(proof))
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.store.cachedUpload(for: r.clientRef).path), "temp copy removed")
        let creates = await server.createCalls
        XCTAssertEqual(creates.count, 1)
        let storedOpt = await server.storedBytes(r.videoID!)
        let stored = try XCTUnwrap(storedOpt)
        XCTAssertEqual(stored.subdata(in: 4 ..< 8), Data("ftyp".utf8), "server got an MP4")
        let parts = await server.partUploads
        XCTAssertGreaterThan(parts.count, 1, "fixture should need several parts")
        XCTAssertEqual(parts, Array(1 ... parts.count))
        XCTAssertTrue(c.lastMessage?.contains("Share the password separately") == true)
    }

    func testFailedUploadKeepsFileAndRetryResumesSameLinkWithoutDuplicates() async throws {
        let rec = try await recording()
        let before = try Data(contentsOf: rec)
        await server.setFailures([2: 1])
        let c = makeCoordinator()
        c.maxPartAttempts = 1                       // surface the failure instead of auto-retrying
        await c.shareAndWait(rec, access: testAccess)

        guard case .failed(let msg) = c.phase(for: rec) else { return XCTFail("expected failure, got \(c.phase(for: rec))") }
        XCTAssertTrue(msg.contains("safe on this Mac"), msg)
        XCTAssertEqual(clipboard.all, [], "no link copied for a failed upload")
        XCTAssertEqual(try Data(contentsOf: rec), before, "local recording kept intact")
        let failed = try XCTUnwrap(c.record(for: rec))
        XCTAssertEqual(failed.status, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: c.store.cachedUpload(for: failed.clientRef).path), "upload copy kept for retry")

        await c.shareAndWait(rec, access: testAccess)                   // Retry
        guard case .ready(let link) = c.phase(for: rec) else { return XCTFail("retry: \(c.phase(for: rec))") }
        let r = try XCTUnwrap(c.record(for: rec))
        XCTAssertEqual(r.clientRef, failed.clientRef)
        XCTAssertEqual(r.videoID, failed.videoID, "same video → same link")
        let creates = await server.createCalls
        XCTAssertEqual(Set(creates), [failed.clientRef])
        let videos = await server.videos
        XCTAssertEqual(videos.count, 1, "no duplicate link on the server")
        let parts = await server.partUploads
        XCTAssertEqual(parts.filter { $0 == 1 }.count, 1, "part 1 was not uploaded twice (resume)")
        XCTAssertEqual(clipboard.all, [link.absoluteString])
    }

    func testTransientPartErrorsAreRetriedAutomatically() async throws {
        let rec = try await recording()
        await server.setFailures([1: 2, 3: 1])
        let c = makeCoordinator()
        c.maxPartAttempts = 3
        await c.shareAndWait(rec, access: testAccess)
        guard case .ready = c.phase(for: rec) else { return XCTFail("\(c.phase(for: rec))") }
        let creates = await server.createCalls
        XCTAssertEqual(creates.count, 1)
    }

    func testSharingAgainCopiesTheExistingLinkWithoutUploading() async throws {
        let rec = try await recording()
        let c = makeCoordinator()
        await c.shareAndWait(rec, access: testAccess)
        let parts = await server.partUploads.count
        await c.shareAndWait(rec, access: testAccess)
        let partsAfter = await server.partUploads.count
        let creates = await server.createCalls.count
        XCTAssertEqual(parts, partsAfter)
        XCTAssertEqual(creates, 1)
        XCTAssertEqual(clipboard.all.count, 2)
        XCTAssertEqual(Set(clipboard.all).count, 1)
    }

    func testNoServerConfiguredNeverTouchesTheNetwork() async throws {
        let rec = try await recording()
        let c = makeCoordinator(server: "")
        await c.shareAndWait(rec, access: testAccess)
        guard case .failed(let msg) = c.phase(for: rec) else { return XCTFail() }
        XCTAssertTrue(msg.contains("Sharing isn't set up"), msg)
        XCTAssertEqual(apiMade, 0)
        XCTAssertNil(c.record(for: rec))
    }

    func testPlainHTTPToARemoteHostIsRefused() async throws {
        let rec = try await recording()
        let c = makeCoordinator(server: "http://share.example.com")
        await c.shareAndWait(rec, access: testAccess)
        guard case .failed(let msg) = c.phase(for: rec) else { return XCTFail() }
        XCTAssertTrue(msg.contains("https://"), msg)
        XCTAssertEqual(apiMade, 0)
    }

    func testTooLargeForServerIsRefusedBeforeAnyUpload() async throws {
        let rec = try await recording()
        await server.setMaxUpload(10_000)
        let c = makeCoordinator()
        await c.shareAndWait(rec, access: testAccess)
        guard case .failed(let msg) = c.phase(for: rec) else { return XCTFail("\(c.phase(for: rec))") }
        XCTAssertTrue(msg.contains("too long to share"), msg)
        let creates = await server.createCalls
        XCTAssertEqual(creates, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec.path))
    }

    func testRevokeThenShareAgainMakesANewLink() async throws {
        let rec = try await recording()
        let c = makeCoordinator()
        await c.shareAndWait(rec, access: testAccess)
        let first = try XCTUnwrap(c.record(for: rec))
        await c.revokeLink(for: rec)
        XCTAssertEqual(c.record(for: rec)?.status, .revoked)
        XCTAssertEqual(c.phase(for: rec), .idle)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rec.path), "revoking never deletes the recording")
        let revoked = await server.videos[first.videoID!]?.remote.status
        XCTAssertEqual(revoked, "revoked")

        await c.shareAndWait(rec, access: testAccess)
        let second = try XCTUnwrap(c.record(for: rec))
        XCTAssertNotEqual(second.clientRef, first.clientRef)
        XCTAssertNotEqual(second.videoID, first.videoID)
        XCTAssertEqual(second.status, .ready)
    }

    func testSwitchingServersRequiresNewConsentAndKeepsBothLinks() async throws {
        let rec = try await recording()
        let c = makeCoordinator()
        c.inviteCode = "first-server"
        await c.shareAndWait(rec, access: testAccess)
        let first = try XCTUnwrap(c.record(for: rec))
        XCTAssertEqual(first.status, .ready)
        c.serverAddress = "https://second.test"
        XCTAssertEqual(c.phase(for: rec), .idle)
        XCTAssertEqual(c.inviteCode, "")
        c.copyLink(for: rec)
        XCTAssertEqual(clipboard.all.count, 1)
        let creates = await server.createCalls
        XCTAssertEqual(creates.count, 1)
        XCTAssertNil(c.record(for: rec))

        await c.shareAndWait(rec, access: testAccess)
        let second = try XCTUnwrap(c.record(for: rec))
        XCTAssertNotEqual(first.clientRef, second.clientRef)
        c.serverAddress = "https://share.test"
        c.copyLink(for: rec)
        XCTAssertEqual(clipboard.all.last, first.url)
        XCTAssertEqual(clipboard.all.count, 3)
    }

    func testConcurrentFirstSharesRegisterOnce() async throws {
        let a = try await recording()
        let b = dir.appendingPathComponent("other.mov")
        try FileManager.default.copyItem(at: a, to: b)
        let c = makeCoordinator()
        c.share(a, access: testAccess)
        c.share(b, access: testAccess)
        await c.shareAndWait(a, access: testAccess)
        await c.shareAndWait(b, access: testAccess)
        XCTAssertEqual(c.record(for: a)?.status, .ready)
        XCTAssertEqual(c.record(for: b)?.status, .ready)
        let calls = await server.registerCalls
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(c.hasActiveUploads)
    }

    func testRemoteRevocationClearsLibraryAndCopyDoesNotReshare() async throws {
        let rec = try await recording()
        let c = makeCoordinator()
        await c.shareAndWait(rec, access: testAccess)
        let id = try XCTUnwrap(c.record(for: rec)?.videoID)
        let token = try XCTUnwrap(c.store.token(for: "https://share.test"))
        _ = try await server.revoke(token: token, id: id)
        await c.refreshLinks()
        XCTAssertEqual(c.record(for: rec)?.status, .revoked)
        XCTAssertEqual(c.phase(for: rec), .idle)
        c.copyLink(for: rec)
        XCTAssertEqual(clipboard.all.count, 1)
        let calls = await server.createCalls
        XCTAssertEqual(calls.count, 1)
    }

    func testExpiredLinkCannotBeCopiedOrUploadedByCopyAction() throws {
        let c = makeCoordinator()
        let url = dir.appendingPathComponent("expired.mov")
        var record = ShareRecord(recordingPath: url.standardizedFileURL.path,
                                 serverOrigin: c.serverAddress, clientRef: "old", status: .ready)
        record.url = "https://share.test/v/old"
        record.expiresAt = "2020-01-01T00:00:00.000Z"
        c.store.save(record)
        c.copyLink(for: url)
        XCTAssertEqual(c.phase(for: url), .idle)
        XCTAssertTrue(clipboard.all.isEmpty)
        XCTAssertEqual(apiMade, 0)
    }

    func testServerAddressRules() throws {
        XCTAssertEqual(try ShareServerAddress.validate(" https://share.example.com/ ").absoluteString, "https://share.example.com")
        XCTAssertEqual(try ShareServerAddress.validate("http://127.0.0.1:8787").absoluteString, "http://127.0.0.1:8787")
        XCTAssertNoThrow(try ShareServerAddress.validate("http://localhost:8787"))
        XCTAssertThrowsError(try ShareServerAddress.validate("http://share.example.com"))
        XCTAssertThrowsError(try ShareServerAddress.validate("ftp://x"))
        XCTAssertThrowsError(try ShareServerAddress.validate(""))
        XCTAssertEqual(ShareServerAddress.origin(of: URL(string: "http://127.0.0.1:8787/x")!), "http://127.0.0.1:8787")
    }

    func testCredentialsFileIsPrivate() throws {
        let store = ShareStore(directory: dir.appendingPathComponent("s"), cacheDirectory: dir.appendingPathComponent("c"))
        store.setToken("t", for: "https://x")
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("s/credentials.json").path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("s").path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }
}
