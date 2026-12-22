import CoreImage
import AVFoundation
import XCTest
@testable import MangoLoom

@MainActor
final class QuickRecordTests: XCTestCase {
    func testDefaultsAndScriptSurviveRelaunch() throws {
        let name = "MangoLoomTests.settings.\(UUID())"
        let store = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        let m = AppModel(defaults: store)
        XCTAssertEqual(m.quality, .high)
        XCTAssertTrue(m.systemAudioEnabled)
        XCTAssertEqual(m.bubbleSize, .medium)
        XCTAssertEqual(m.bubbleShape, .circle)
        m.chooseCamera("usb")
        XCTAssertTrue(m.bubbleEnabled)
        m.chooseCamera("")
        XCTAssertFalse(m.bubbleEnabled)
        m.chooseMicrophone("")
        XCTAssertTrue(m.manuallyPickedMic)
        m.notesText = "First line\n**Second line**"
        m.notesVisible = true
        m.notesVisible = false
        m.quality = .best
        m.systemAudioDefault = false
        let restored = AppModel(defaults: store)
        XCTAssertEqual(restored.notesText, m.notesText)
        XCTAssertEqual(restored.quality, .best)
        XCTAssertFalse(restored.systemAudioEnabled)
        restored.notesText = ""
        XCTAssertTrue(AppModel(defaults: store).notesText.isEmpty)
        XCTAssertEqual(AppSection.allCases.map(\.title), ["Record", "Library", "Shared Links", "Transcribe", "Settings"])
    }

    func testReportSavesOnlySelectedEventsAndNeverOverwrites() throws {
        let dir = makeTempDir()
        let log = dir.appendingPathComponent("sample.log")
        let lines = ["2026-01-01T11:59:59Z before", "2026-01-01T12:00:00Z one",
                     "2026-01-01T12:01:00Z two", "2026-01-01T12:01:01Z after"]
        try lines.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T12:00:00Z"))
        let one = try IncidentReport.save(from: start, through: start.addingTimeInterval(60), log: log, folder: dir)
        let two = try IncidentReport.save(from: start, through: start, log: log, folder: dir)
        XCTAssertNotEqual(one, two)
        XCTAssertEqual(try String(contentsOf: one, encoding: .utf8), lines[1] + "\n" + lines[2] + "\n")
        XCTAssertThrowsError(try IncidentReport.save(from: start, through: start.addingTimeInterval(-1), log: log, folder: dir))
    }

    func testSwitchSourcesKeepsQualityAndProducesOneMovie() async throws {
        let dir = makeTempDir()
        let a = try await SyntheticRecording.make(in: dir, name: "full.mov", .init(width: 640, height: 360, seconds: 1, audioTrackCount: 0))
        let b = try await SyntheticRecording.make(in: dir, name: "crop.mov", .init(width: 300, height: 300, seconds: 1, audioTrackCount: 0, greenScreen: true))
        var seen: [SegmentParams] = []
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir) { p, url in
            seen.append(p)
            try FileManager.default.copyItem(at: p.region == nil ? a : b, to: url)
        })
        let region = CaptureRegion(displayID: 1, rect: CGRect(x: 4, y: 4, width: 300, height: 300))
        var result: URL?
        recorder.onFinished = { result = $0 }
        await recorder.start(.init(micID: "old", systemAudio: false, bubbleEnabled: false, region: nil, quality: .high))
        await recorder.pause()
        recorder.updateSources(.init(micID: "new", systemAudio: true, bubbleEnabled: true, region: region, quality: .standard))
        await recorder.resume()
        await recorder.finish()
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen.last?.quality, .high)
        XCTAssertEqual(seen.last?.micID, "new")
        XCTAssertEqual(seen.last?.region, region)
        XCTAssertTrue(seen.last?.systemAudio == true && seen.last?.bubbleEnabled == true)
        let output = AVURLAsset(url: try XCTUnwrap(result))
        let duration = try await output.load(.duration).seconds
        XCTAssertEqual(duration, 2, accuracy: 0.05)
        let gen = AVAssetImageGenerator(asset: output)
        gen.requestedTimeToleranceBefore = .zero
        let (frame, _) = try await gen.image(at: CMTime(seconds: 1.5, preferredTimescale: 600))
        XCTAssertEqual(frame.width, 640)
        let ci = CIImage(cgImage: frame)
        var rgba = [UInt8](repeating: 0, count: 4)
        let context = CIContext()
        context.render(ci, toBitmap: &rgba, rowBytes: 4, bounds: CGRect(x: 320, y: 180, width: 1, height: 1),
                       format: .RGBA8, colorSpace: nil)
        XCTAssertTrue(rgba[1] > 150 && rgba[0] < 100)
    }

    func testMicWriterRecordsDecodedAudioWithoutHardware() async throws {
        let dir = makeTempDir()
        let source = AVURLAsset(url: try SyntheticRecording.makeSpeechAAC(in: dir))
        let tracks = try await source.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: source)
        let audio = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first),
            outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        reader.add(audio)
        XCTAssertTrue(reader.startReading())
        let file = dir.appendingPathComponent("voice.m4a")
        let mic = MicRecorder()
        let started = await mic.startSegment(to: file)
        XCTAssertTrue(started)
        while let sample = audio.copyNextSampleBuffer() {
            mic.appendSample(sample)
            try await Task.sleep(nanoseconds: 3_000_000)
        }
        let ready = await mic.waitForFirstSample()
        XCTAssertTrue(ready)
        let time = await mic.stopSegment()
        XCTAssertNotNil(time)
        let duration = try await AVURLAsset(url: file).load(.duration)
        XCTAssertGreaterThan(duration.seconds, 1.5)
        mic.end()
    }

    func testMeetingWriterHandlesStopBeforeFirstSample() async throws {
        let recorder = MicRecorder()
        let file = makeTempDir().appendingPathComponent("test.m4a")
        let started = await recorder.startSegment(to: file)
        XCTAssertTrue(started)
        let startTime = await recorder.stopSegment()
        XCTAssertNil(startTime)
        recorder.end()
    }

    func testMeetingChangesAreaWithoutMixingAudio() async throws {
        let dir = makeTempDir()
        let a = try await SyntheticRecording.make(in: dir, name: "screen.mov", .init(width: 480, height: 270, seconds: 3))
        let b = try await SyntheticRecording.make(in: dir, name: "area.mov", .init(width: 270, height: 270, seconds: 3))
        let mic = try SyntheticRecording.makeSpeechAAC(in: dir)
        let output = dir.appendingPathComponent("joined.mov")
        try await RecordingAssembler.merge([a, b], meeting: true, microphones: [
            a: .init(url: mic, offset: -0.1), b: .init(url: mic, offset: 0.2)
        ], to: output)
        let asset = AVURLAsset(url: output)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 2)
        for track in tracks {
            let span = try await track.load(.timeRange)
            XCTAssertGreaterThan(span.duration.seconds, 4.0)
        }
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 6, accuracy: 0.05)
    }

    func testIndependentMeetingSpeechDuringOverlap() async throws {
        let dir = makeTempDir()
        let screen = try await SyntheticRecording.make(in: dir, .init(width: 480, height: 270, seconds: 5))
        let mic = try SyntheticRecording.makeSpeechAAC(in: dir, text: "The weather in London is very sunny today.")
        let movie = dir.appendingPathComponent("call.mov")
        try await RecordingAssembler.merge([screen], meeting: true, microphones: [screen: .init(url: mic, offset: 0.12)], to: movie)
        let asset = AVURLAsset(url: movie)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 2)
        let t = try await Transcriber().transcribe(movie, locale: Locale(identifier: "en_US"), progress: { _ in })
        let caller = try XCTUnwrap(t.words.first { $0.speaker == "Call" })
        let local = try XCTUnwrap(t.words.first { $0.speaker == "You" })
        XCTAssertTrue(caller.text.lowercased().contains("fox"))
        XCTAssertTrue(local.text.lowercased().contains("london"))
        XCTAssertLessThan(local.start, caller.start + caller.duration)
        XCTAssertLessThan(caller.start, local.start + local.duration)
        XCTAssertTrue(t.srt.contains("Call:") && t.srt.contains("You:"))
        defer { MeetingDocument(movie).forget() }
        let file = try TranscribeModel.saveMeetingTranscript(t, for: movie, corrections: "London = Berlin")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("You:") && text.contains("Call:") && text.contains("Berlin"))
        XCTAssertTrue(text.hasPrefix("[00:"))
        let duplicate = try TranscribeModel.saveMeetingTranscript(t, for: movie, corrections: "")
        XCTAssertNotEqual(file, duplicate)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
        let stamped = TranscribeModel.secondLines(from: t.words)
        XCTAssertTrue(stamped.contains { $0.text.hasPrefix("You:") })
        XCTAssertTrue(stamped.contains { $0.text.hasPrefix("Call:") })
    }
}
