import XCTest
@testable import MangoLoom

/// The app's real sharing client against the real (local) share server.
/// Runs only when started by `npm run test:swift` in share-server/, which
/// starts a local server plus a proxy that drops part 2 halfway through.
@MainActor
final class ShareIntegrationTests: XCTestCase {
    func testDroppedUploadRetryOneLinkWatchableThenRevoked() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let proxy = env["MANGO_SHARE_TEST_SERVER"], let direct = env["MANGO_SHARE_TEST_DIRECT"] else {
            throw XCTSkip("run via `npm run test:swift` in share-server/")
        }
        let dir = makeTempDir()
        let suite = "MangoLoomTests.shareint.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let clipboard = ClipboardBox()
        let c = ShareCoordinator(store: ShareStore(directory: dir.appendingPathComponent("state"),
                                                   cacheDirectory: dir.appendingPathComponent("cache")),
                                 defaults: defaults,
                                 copyToClipboard: { clipboard.copy($0) })
        c.serverAddress = proxy
        c.maxPartAttempts = 1          // let the dropped part surface as a failure

        // A recording whose web copy spans several 5 MiB parts.
        var o = SyntheticRecording.Options(); o.width = 1920; o.height = 1080; o.seconds = 6; o.fps = 30; o.noisy = true
        let rec = try await SyntheticRecording.make(in: dir.appendingPathComponent("rec"), o)
        let original = try Data(contentsOf: rec)

        // 1. The connection drops during part 2 → clear failure, nothing lost.
        await c.shareAndWait(rec, access: testAccess)
        guard case .failed(let msg) = c.phase(for: rec) else { return XCTFail("expected failure, got \(c.phase(for: rec))") }
        print("FAILED AS EXPECTED: \(msg)")
        XCTAssertEqual(clipboard.all, [])
        XCTAssertEqual(try Data(contentsOf: rec), original, "local recording intact after failed upload")
        let failed = try XCTUnwrap(c.record(for: rec))
        let upload = c.store.cachedUpload(for: failed.clientRef)
        let uploadSize = MP4Exporter.fileSize(upload)
        XCTAssertGreaterThan(uploadSize, 2 * 5 * 1024 * 1024, "fixture must span 3+ parts")

        // 2. Retry → resumes, one link, copied.
        await c.shareAndWait(rec, access: testAccess)
        guard case .ready(let link) = c.phase(for: rec) else { return XCTFail("retry: \(c.phase(for: rec))") }
        let done = try XCTUnwrap(c.record(for: rec))
        XCTAssertEqual(done.videoID, failed.videoID, "retry reused the same video")
        XCTAssertEqual(clipboard.all, [link.absoluteString])
        await c.refreshLinks()
        XCTAssertEqual(c.links.count, 1, "exactly one link on the server")
        XCTAssertEqual(c.links.first?.status, "ready")
        XCTAssertEqual(c.links.first?.sizeBytes, uploadSize)

        // 3. A new viewer must unlock before playback.
        let page = link.absoluteString.replacingOccurrences(of: proxy, with: direct)
        let anon = URLSession(configuration: .ephemeral)
        let (html, resp) = try await anon.data(from: URL(string: page)!)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        let locked = String(decoding: html, as: UTF8.self)
        XCTAssertTrue(locked.contains("Private recording"))
        XCTAssertFalse(locked.contains("<video"))
        XCTAssertFalse(locked.contains(testAccess.password))
        let viewerURL = try XCTUnwrap(URL(string: page))
        var unlock = URLRequest(url: viewerURL)
        unlock.httpMethod = "POST"
        unlock.setValue(direct, forHTTPHeaderField: "Origin")
        unlock.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let proof = try await testAccess.proof(for: done.clientRef)
        unlock.httpBody = try JSONEncoder().encode(["proof": proof])
        let (_, accepted) = try await anon.data(for: unlock)
        XCTAssertEqual((accepted as? HTTPURLResponse)?.statusCode, 204)
        let (player, _) = try await anon.data(from: viewerURL)
        let text = String(decoding: player, as: UTF8.self)
        XCTAssertTrue(text.contains("Password protected"))
        let src = try XCTUnwrap(text.range(of: #"src="([^"]+)""#, options: .regularExpression).map {
            String(text[$0]).dropFirst(5).dropLast().replacingOccurrences(of: "&amp;", with: "&")
        })
        var range = URLRequest(url: URL(string: src)!)
        range.setValue("bytes=0-11", forHTTPHeaderField: "Range")
        let (head, hr) = try await anon.data(for: range)
        XCTAssertEqual((hr as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(head.subdata(in: 4 ..< 8), Data("ftyp".utf8))

        // 4. Revoke → link and media stop working; the recording stays.
        await c.revokeLink(for: rec)
        XCTAssertEqual(c.record(for: rec)?.status, .revoked)
        let (_, gone) = try await anon.data(from: URL(string: page)!)
        XCTAssertEqual((gone as? HTTPURLResponse)?.statusCode, 410)
        let (_, goneMedia) = try await anon.data(for: range)
        XCTAssertEqual((goneMedia as? HTTPURLResponse)?.statusCode, 410)
        XCTAssertEqual(try Data(contentsOf: rec), original)
    }
}
