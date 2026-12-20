import AVFoundation
import XCTest
@testable import MangoLoom

final class MP4ExporterTests: XCTestCase {
    /// The default recording preset is HEVC .mov — exporting must re-encode to
    /// a real H.264/AAC MP4 of the same length, and leave the source untouched.
    func testHEVCRecordingExportsToCompatibleMP4() async throws {
        let dir = makeTempDir()
        let src = try await SyntheticRecording.make(in: dir)
        let before = try Data(contentsOf: src)
        let dest = dir.appendingPathComponent("out.mp4")

        let progress = ProgressBox()
        let r = try await MP4Exporter.export(src, to: dest, profile: .compatible) { progress.record($0) }

        XCTAssertTrue(MP4Exporter.isMP4Container(dest))
        XCTAssertEqual(r.videoCodec, "avc1")
        XCTAssertEqual(r.audioTracks, 1)
        XCTAssertEqual(r.width, 1280)
        XCTAssertEqual(r.height, 720)
        XCTAssertEqual(r.duration, 4.0, accuracy: 0.2)
        XCTAssertFalse(r.remuxedWithoutReencode)
        XCTAssertEqual(progress.last, 1.0)
        XCTAssertEqual(try Data(contentsOf: src), before, "source recording must not change")
        XCTAssertTrue(leftovers(in: dir).isEmpty, "no partial files left behind: \(leftovers(in: dir))")
    }

    /// H.264 sources with one audio track are remuxed losslessly (fast path).
    func testH264RecordingIsRemuxedWithoutReencode() async throws {
        let dir = makeTempDir()
        var o = SyntheticRecording.Options(); o.codec = .h264
        let src = try await SyntheticRecording.make(in: dir, o)
        let r = try await MP4Exporter.export(src, to: dir.appendingPathComponent("out.mp4"), profile: .compatible)
        XCTAssertTrue(r.remuxedWithoutReencode)
        XCTAssertEqual(r.videoCodec, "avc1")
        XCTAssertEqual(r.audioTracks, 1)
    }

    /// Meeting mode (system audio + mic) can produce two audio tracks; browsers
    /// only play the first, so exports must mix them into one.
    func testMultipleAudioTracksAreMixedIntoOne() async throws {
        let dir = makeTempDir()
        var o = SyntheticRecording.Options(); o.codec = .h264; o.audioTrackCount = 2
        let src = try await SyntheticRecording.make(in: dir, o)
        let srcAudio = try await AVURLAsset(url: src).loadTracks(withMediaType: .audio).count
        XCTAssertEqual(srcAudio, 2, "fixture should have two audio tracks")
        for profile in [MP4ExportProfile.compatible, .web] {
            let r = try await MP4Exporter.export(src, to: dir.appendingPathComponent("out-\(profile).mp4"), profile: profile)
            XCTAssertEqual(r.audioTracks, 1, "\(profile)")
            XCTAssertFalse(r.remuxedWithoutReencode)
        }
    }

    /// Share uploads are capped at 1080p H.264 and fast-start.
    func testWebProfileScalesDown4KToAtMost1080p() async throws {
        let dir = makeTempDir()
        var o = SyntheticRecording.Options(); o.width = 3840; o.height = 2160; o.seconds = 2
        let src = try await SyntheticRecording.make(in: dir, o)
        let r = try await MP4Exporter.export(src, to: dir.appendingPathComponent("web.mp4"), profile: .web)
        XCTAssertEqual(r.videoCodec, "avc1")
        XCTAssertLessThanOrEqual(r.width, 1920)
        XCTAssertLessThanOrEqual(r.height, 1080)
        XCTAssertTrue(Self.moovBeforeMdat(r.url), "web MP4 must be fast-start (moov before mdat)")
        print(String(format: "WEB EXPORT: %dx%d %.2f Mbps", r.width, r.height, Double(r.bytes) * 8 / r.duration / 1e6))
    }

    /// 60 fps recordings become 30 fps share copies.
    func testWebProfileCapsFrameRateAt30() async throws {
        let dir = makeTempDir()
        var o = SyntheticRecording.Options(); o.seconds = 2; o.fps = 60
        let src = try await SyntheticRecording.make(in: dir, o)
        let r = try await MP4Exporter.export(src, to: dir.appendingPathComponent("web.mp4"), profile: .web)
        let track = try await AVURLAsset(url: r.url).loadTracks(withMediaType: .video)[0]
        let fps = try await track.load(.nominalFrameRate)
        XCTAssertEqual(Double(fps), 30, accuracy: 1.5)
        XCTAssertEqual(r.duration, 2.0, accuracy: 0.2)
    }

    /// Over the share cap at 1080p → automatic 720p pass; still over → a clear
    /// "too long to share" error and no file.
    func testWebProfileFallsBackTo720pThenRefuses() async throws {
        let dir = makeTempDir()
        var o = SyntheticRecording.Options(); o.width = 1920; o.height = 1080; o.seconds = 3; o.fps = 30; o.noisy = true
        let src = try await SyntheticRecording.make(in: dir, o)
        let full = try await MP4Exporter.export(src, to: dir.appendingPathComponent("a.mp4"), profile: .web)
        XCTAssertEqual(full.height, 1080)
        let smaller = try await MP4Exporter.export(src, to: dir.appendingPathComponent("b.mp4"), profile: .web,
                                                   shareLimit: full.bytes - 1)
        XCTAssertEqual(smaller.height, 720, "fell back to 720p")
        XCTAssertLessThan(smaller.bytes, full.bytes)
        let dest = dir.appendingPathComponent("c.mp4")
        do {
            _ = try await MP4Exporter.export(src, to: dest, profile: .web, shareLimit: 1000)
            XCTFail("expected tooLargeToShare")
        } catch MP4ExportError.tooLargeToShare(_, let limit) {
            XCTAssertEqual(limit, 1000)
            XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
        }
        XCTAssertTrue(leftovers(in: dir).isEmpty, "\(leftovers(in: dir))")
    }

    /// Measure the share copy of any real recording (opt-in, never uploads):
    ///   MANGO_EXPORT_SAMPLE="/path/to/recording.mov" swift test --filter testMeasureWebExportOfSample
    func testMeasureWebExportOfSample() async throws {
        guard let path = ProcessInfo.processInfo.environment["MANGO_EXPORT_SAMPLE"] else {
            throw XCTSkip("set MANGO_EXPORT_SAMPLE to measure a real recording")
        }
        let dir = makeTempDir()
        let src = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let start = Date()
        let r = try await MP4Exporter.export(src, to: dir.appendingPathComponent("web.mp4"), profile: .web)
        let mbps = Double(r.bytes) * 8 / r.duration / 1e6
        print(String(format: "SAMPLE %@: %.0fs → %dx%d, %.1f MB, %.2f Mbps (%.1f MB/min), encoded in %.1fs",
                     src.lastPathComponent, r.duration, r.width, r.height, Double(r.bytes) / 1e6, mbps,
                     mbps * 60 / 8, Date().timeIntervalSince(start)))
    }

    /// Rotated (portrait) sources keep their orientation and fit 1080×1920.
    func testOutputSizeFitsAndStaysEven() {
        XCTAssertTrue(WebTranscoder.outputSize(for: CGSize(width: 3456, height: 2234)) == (1670, 1080))
        XCTAssertTrue(WebTranscoder.outputSize(for: CGSize(width: 1080, height: 2400)) == (864, 1920))
        XCTAssertTrue(WebTranscoder.outputSize(for: CGSize(width: 1281, height: 721)) == (1282, 722))
        XCTAssertTrue(WebTranscoder.outputSize(for: CGSize(width: 640, height: 360)) == (640, 360))
    }

    /// Smaller sources are not upscaled by the compatible preset.
    func testCompatibleProfileDoesNotUpscale() async throws {
        let dir = makeTempDir()
        var o = SyntheticRecording.Options(); o.width = 640; o.height = 360; o.seconds = 1
        let src = try await SyntheticRecording.make(in: dir, o)
        let r = try await MP4Exporter.export(src, to: dir.appendingPathComponent("o.mp4"), profile: .compatible)
        XCTAssertEqual(r.width, 640)
        XCTAssertEqual(r.height, 360)
    }

    func testMissingSourceGivesClearError() async {
        let dir = makeTempDir()
        do {
            _ = try await MP4Exporter.export(dir.appendingPathComponent("nope.mov"),
                                             to: dir.appendingPathComponent("o.mp4"), profile: .compatible)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? MP4ExportError, .sourceMissing)
            XCTAssertTrue(error.localizedDescription.contains("missing"))
        }
    }

    /// An "empty" recording (audio only / no video) can't be exported — and the
    /// message says so instead of a raw AVFoundation code.
    func testRecordingWithoutVideoIsRejectedClearly() async throws {
        let dir = makeTempDir()
        let audioOnly = try SyntheticRecording.makeSpeechAAC(in: dir)
        do {
            _ = try await MP4Exporter.export(audioOnly, to: dir.appendingPathComponent("o.mp4"), profile: .compatible)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? MP4ExportError, .noVideoTrack)
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("o.mp4").path))
        }
    }

    func testGarbageFileIsRejectedWithoutPartialOutput() async throws {
        let dir = makeTempDir()
        let junk = dir.appendingPathComponent("broken.mov")
        try Data(repeating: 0x42, count: 300_000).write(to: junk)
        do {
            _ = try await MP4Exporter.export(junk, to: dir.appendingPathComponent("o.mp4"), profile: .compatible)
            XCTFail("expected an error")
        } catch {
            XCTAssertNotNil(error as? MP4ExportError)
        }
        XCTAssertTrue(leftovers(in: dir).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("o.mp4").path))
    }

    func testCancellationLeavesNoFile() async throws {
        let dir = makeTempDir()
        var o = SyntheticRecording.Options(); o.width = 3840; o.height = 2160; o.seconds = 6
        let src = try await SyntheticRecording.make(in: dir, o)
        let dest = dir.appendingPathComponent("o.mp4")
        let task = Task { try await MP4Exporter.export(src, to: dest, profile: .compatible) }
        try await Task.sleep(nanoseconds: 150_000_000)
        task.cancel()
        do {
            _ = try await task.value
            // Finishing before the cancel landed is acceptable on a fast Mac.
        } catch {
            XCTAssertEqual(error as? MP4ExportError, .cancelled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
        }
        XCTAssertTrue(leftovers(in: dir).isEmpty)
    }

    // MARK: helpers

    private func leftovers(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.contains(".partial") }
    }

    /// Walk top-level ISO-BMFF boxes; fast-start means `moov` precedes `mdat`.
    static func moovBeforeMdat(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        var offset = 0
        while offset + 8 <= data.count {
            let size = data[offset ..< offset + 4].reduce(0) { $0 << 8 | Int($1) }
            let type = String(bytes: data[offset + 4 ..< offset + 8], encoding: .ascii) ?? ""
            if type == "moov" { return true }
            if type == "mdat" { return false }
            guard size >= 8 else { return false }
            offset += size
        }
        return false
    }
}

final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func record(_ v: Double) { lock.lock(); values.append(v); lock.unlock() }
    var last: Double? { lock.lock(); defer { lock.unlock() }; return values.last }
}
