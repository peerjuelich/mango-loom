import XCTest
@testable import MangoLoom

/// Runs the app's real on-device Transcriber end to end on a recording-shaped
/// file (HEVC .mov + AAC speech). Proves the existing transcript flow still
/// works after the export/sharing changes — and that it needs no server.
@MainActor
final class TranscriberIntegrationTests: XCTestCase {
    func testTranscribesSpeechInARecordingOnDevice() async throws {
        let dir = makeTempDir()
        let rec = try await SyntheticRecording.make(in: dir)
        let t = try await Transcriber().transcribe(rec, locale: Locale(identifier: "en_US"),
                                                     progress: { _ in })
        let text = t.text.lowercased()
        print("TRANSCRIPT: \(t.text)")
        XCTAssertTrue(text.contains("fox"), "expected the spoken words, got: \(t.text)")
        XCTAssertTrue(text.contains("brown"), "expected the spoken words, got: \(t.text)")
        XCTAssertFalse(t.words.isEmpty, "word timings feed the Timestamps view")
        XCTAssertTrue(t.srt.contains("-->"))
    }

    /// The exported MP4 (incl. a mixed-down meeting recording) still carries
    /// intelligible audio — i.e. the mixdown didn't silence it.
    func testMixedDownMP4StillTranscribes() async throws {
        let dir = makeTempDir()
        var o = SyntheticRecording.Options(); o.audioTrackCount = 2
        let rec = try await SyntheticRecording.make(in: dir, o)
        let mp4 = try await MP4Exporter.export(rec, to: dir.appendingPathComponent("m.mp4"), profile: .web)
        let t = try await Transcriber().transcribe(mp4.url, locale: Locale(identifier: "en_US"), progress: { _ in })
        XCTAssertTrue(t.text.lowercased().contains("fox"), "got: \(t.text)")
    }
}

/// The `--selftest` post-recording checks, on a synthetic take with speech.
@MainActor
final class SelfTestChecksTests: XCTestCase {
    func testChecksPassOnARecordingWithSpeech() async throws {
        let previous = UserDefaults.standard.string(forKey: "transcribeLocaleID")
        UserDefaults.standard.set("en_US", forKey: "transcribeLocaleID")
        addTeardownBlock { UserDefaults.standard.set(previous, forKey: "transcribeLocaleID") }
        let rec = try await SyntheticRecording.make(in: makeTempDir())
        let lines = await SelfTestChecks.run(on: rec)
        print(lines.joined(separator: "\n"))
        XCTAssertEqual(lines.count, 5)
        for l in lines { XCTAssertTrue(l.contains(": PASS"), l) }
        XCTAssertTrue(lines.last!.lowercased().contains("fox"))
    }
}
