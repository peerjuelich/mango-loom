import AVFoundation
import XCTest
@testable import MangoLoom

@MainActor
final class RecordingLifecycleTests: XCTestCase {
    private let params = SegmentParams(micID: nil, systemAudio: true, bubbleEnabled: false, region: nil, quality: .high)

    private func clip(in root: URL, tracks: Int = 0, duration: Double = 1) async throws -> URL {
        var options = SyntheticRecording.Options()
        options.audioTrackCount = tracks
        options.seconds = duration
        options.width = 480
        options.height = 270
        options.fps = 30
        return try await SyntheticRecording.make(in: root, name: UUID().uuidString + ".mov", options)
    }

    func testWebExportRetainsFramesPastOneHour() async throws {
        // Sparse frames exercise the long timeline without recording in real time.
        let dir = makeTempDir()
        let options = SyntheticRecording.Options(width: 320, height: 180, seconds: 3602,
                                                 fps: 1, codec: .h264, audioTrackCount: 0)
        let input = try await SyntheticRecording.make(in: dir, options)
        let result = try await MP4Exporter.export(input, to: dir.appendingPathComponent("long.mp4"), profile: .web)
        XCTAssertEqual(result.duration, 3602, accuracy: 1)
        let reader = AVAssetImageGenerator(asset: AVURLAsset(url: result.url))
        reader.requestedTimeToleranceBefore = .zero
        let frame = try await reader.image(at: CMTime(seconds: 3600, preferredTimescale: 600))
        XCTAssertGreaterThanOrEqual(frame.actualTime.seconds, 3600)
    }

    func testPauseResumeFinishPreservesBothAudioTracksAndBlocksReentry() async throws {
        let dir = makeTempDir()
        let input = try await clip(in: dir, tracks: 2)
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir) { _, url in
            try FileManager.default.copyItem(at: input, to: url)
        })
        var saved: [URL] = []
        recorder.onFinished = { if let url = $0 { saved.append(url) } }
        var saving: [Bool] = []
        recorder.onSavingChanged = { [weak recorder] value in
            saving.append(value)
            if value { XCTAssertEqual(recorder?.canStart, false) }
        }
        await recorder.start(params)
        XCTAssertEqual(recorder.phase, .recording)
        await recorder.pause()
        await recorder.pause()
        XCTAssertEqual(recorder.clipCount, 1)
        await recorder.resume()
        await recorder.finish()
        await recorder.finish()
        XCTAssertTrue(recorder.canStart)
        XCTAssertEqual(saving, [true, false])
        XCTAssertEqual(saved.count, 1)
        let movie = AVURLAsset(url: try XCTUnwrap(saved.first))
        let seconds = try await movie.load(.duration).seconds
        let tracks = try await movie.loadTracks(withMediaType: .audio)
        XCTAssertEqual(seconds, 2, accuracy: 0.1)
        XCTAssertEqual(tracks.count, 2)
        XCTAssertTrue(RecordingController.pendingSessions(in: dir).isEmpty)
    }

    func testRetakeStartFailureKeepsOnlyTake() async throws {
        let dir = makeTempDir()
        let input = try await clip(in: dir)
        var attempt = 0
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir) { _, url in
            attempt += 1
            if attempt == 2 { throw RecordingError.noDisplay }
            try FileManager.default.copyItem(at: input, to: url)
        })
        var saved: URL?
        recorder.onFinished = { saved = $0 }
        await recorder.start(params)
        await recorder.pause()
        await recorder.retakeLast()
        XCTAssertEqual(recorder.phase, .paused)
        XCTAssertEqual(recorder.clipCount, 1)
        await recorder.finish()
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(saved)), try Data(contentsOf: input))
    }

    func testSuccessfulRetakeThenDiscardNextRecording() async throws {
        let dir = makeTempDir()
        let first = try await clip(in: dir)
        let second = try await clip(in: dir, duration: 1.5)
        var source = first
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir) { _, url in
            try FileManager.default.copyItem(at: source, to: url)
        })
        var saved: URL?
        recorder.onFinished = { saved = $0 }
        await recorder.start(params)
        await recorder.pause()
        source = second
        await recorder.retakeLast()
        await recorder.finish()
        let output = try XCTUnwrap(saved)
        XCTAssertEqual(try Data(contentsOf: output), try Data(contentsOf: second))
        await recorder.start(params)
        await recorder.discard()
        XCTAssertTrue(recorder.canStart)
        XCTAssertTrue(RecordingController.pendingSessions(in: dir).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
    }

    func testLowSpaceBlocksStartAndFallsBackToIndividualClips() async throws {
        let dir = makeTempDir()
        let input = try await clip(in: dir)
        var capacity: Int64 = 0
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir,
            availableBytes: { capacity }) { _, url in
            try FileManager.default.copyItem(at: input, to: url)
        })
        await recorder.start(params)
        XCTAssertTrue(recorder.canStart)
        capacity = .max
        await recorder.start(params)
        await recorder.pause()
        await recorder.resume()
        capacity = 0
        await recorder.finish()
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Mango Loom") }
        XCTAssertEqual(files.count, 2)
        for file in files { XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: input)) }
    }

    func testShortCameraMustNotTruncateScreenOrLoseAudio() async throws {
        let dir = makeTempDir()
        let screen = try await clip(in: dir, tracks: 2, duration: 2)
        let camera = try await clip(in: dir)
        let output = dir.appendingPathComponent("edited.mov")
        try await PiPExporter.export(screen: screen, camera: camera, keyframes: [], to: output)
        let asset = AVURLAsset(url: output)
        let duration = try await asset.load(.duration).seconds
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(duration, 2, accuracy: 0.1)
        XCTAssertEqual(audio.count, 2)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        _ = try await gen.image(at: CMTime(seconds: 1.5, preferredTimescale: 600))
    }

    func testProjectFailureKeepsSourcesAndExistingProject() throws {
        let dir = makeTempDir()
        let screen = dir.appendingPathComponent("input.mov")
        let camera = dir.appendingPathComponent("input-camera.mov")
        try Data([1]).write(to: screen)
        try Data([2]).write(to: camera)
        let ref = try XCTUnwrap(Projects.create(screen: screen, camera: camera, duration: 2, keyframes: [], name: "Take", in: dir))
        try Data([3]).write(to: screen)
        try FileManager.default.removeItem(at: camera)
        XCTAssertNil(Projects.create(screen: screen, camera: camera, duration: 2, keyframes: [], name: "Take", in: dir))
        XCTAssertEqual(try Data(contentsOf: screen), Data([3]))
        XCTAssertEqual(try Data(contentsOf: ref.screenURL), Data([1]))
        XCTAssertEqual(try Data(contentsOf: ref.cameraURL), Data([2]))
    }
}

extension RecordingLifecycleTests {
    func testRepeatedPauseResumeAndMetadata() async throws {
        let dir = makeTempDir()
        let input = try await clip(in: dir)
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir) { _, url in
            try FileManager.default.copyItem(at: input, to: url)
        })
        var saved: URL?
        recorder.onFinished = { saved = $0 }
        await recorder.start(params)
        for n in 1...20 {
            await recorder.pause()
            XCTAssertEqual(recorder.clipCount, n)
            if n < 20 { await recorder.resume() }
        }
        await recorder.finish()
        let url = try XCTUnwrap(saved)
        let (thumbnail, duration) = await RecordingsLibrary.metadata(for: url)
        XCTAssertNotNil(thumbnail)
        XCTAssertEqual(duration, "0:20")
        XCTAssertTrue(RecordingController.pendingSessions(in: dir).isEmpty)
    }

    func testInterruptedCaptureReconnectsAndSavesBothClips() async throws {
        let dir = makeTempDir()
        let input = try await clip(in: dir)
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir) { _, url in
            try FileManager.default.copyItem(at: input, to: url)
        })
        var saved: URL?
        recorder.onFinished = { saved = $0 }
        await recorder.start(params)
        await recorder.recoverFromUnexpectedStop(reason: "Simulated display change")
        XCTAssertEqual(recorder.phase, .recording)
        XCTAssertEqual(recorder.clipCount, 1)
        await recorder.finish()
        let duration = try await AVURLAsset(url: XCTUnwrap(saved)).load(.duration).seconds
        XCTAssertEqual(duration, 2, accuracy: 0.1)
    }

    func testStopWhileResumingIsNotLost() async throws {
        let dir = makeTempDir()
        let input = try await clip(in: dir)
        var resumed: CheckedContinuation<Void, Never>?
        var startCount = 0
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir) { _, url in
            startCount += 1
            if startCount == 2 { await withCheckedContinuation { resumed = $0 } }
            try FileManager.default.copyItem(at: input, to: url)
        })
        var saves = 0
        recorder.onFinished = { if $0 != nil { saves += 1 } }
        await recorder.start(params)
        await recorder.pause()
        let resume = Task { await recorder.resume() }
        for _ in 0..<100 where resumed == nil { await Task.yield() }
        let continuation = try XCTUnwrap(resumed)
        let stop = Task { await recorder.finish() }
        await Task.yield()
        continuation.resume()
        await resume.value
        await stop.value
        XCTAssertTrue(recorder.canStart)
        XCTAssertEqual(saves, 1)
    }

    func testUnreadableRetakeKeepsOriginal() async throws {
        let dir = makeTempDir()
        let input = try await clip(in: dir)
        var retaking = false
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir) { _, url in
            if retaking { try Data(repeating: 3, count: 4096).write(to: url) }
            else { try FileManager.default.copyItem(at: input, to: url) }
        })
        var saved: URL?
        recorder.onFinished = { saved = $0 }
        await recorder.start(params)
        await recorder.pause()
        retaking = true
        await recorder.retakeLast()
        await recorder.pause()
        XCTAssertTrue(recorder.rejectedRetake)
        await recorder.finish()
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(saved)), try Data(contentsOf: input))
    }

    func testFailedSaveCanBeRecoveredAtNextLaunch() async throws {
        let dir = makeTempDir()
        let input = try await clip(in: dir)
        let dest = dir.appendingPathComponent("missing")
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dest) { _, url in
            try FileManager.default.copyItem(at: input, to: url)
        })
        await recorder.start(params)
        await recorder.finish()
        let pending = RecordingController.pendingSessions(in: dir)
        XCTAssertEqual(pending.count, 1)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: false)
        XCTAssertEqual(RecordingController.recoverOrphans(pending, destination: dest), 0)
        let files = try FileManager.default.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(files.first)), try Data(contentsOf: input))
    }

    func testExportDoesNotDestroyExistingDirectoryOrSource() async throws {
        let dir = makeTempDir()
        let input = try await clip(in: dir)
        let original = try Data(contentsOf: input)
        let destination = dir.appendingPathComponent("folder.mp4", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let existing = destination.appendingPathComponent("keep")
        try Data([7]).write(to: existing)
        for url in [input, destination] {
            do {
                _ = try await MP4Exporter.export(input, to: url, profile: .compatible)
                XCTFail("Invalid destination was accepted")
            } catch { }
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data([7]))
        XCTAssertEqual(try Data(contentsOf: input), original)
    }

    func testTimedEditsPersistWithoutColliding() throws {
        let dir = makeTempDir()
        let screen = dir.appendingPathComponent("input.mov")
        let camera = dir.appendingPathComponent("cam.mov")
        try Data([2]).write(to: camera)
        var frames = [Keyframe(t: 0, layout: .defaultBottomRight)]
        var second = BubbleLayout.defaultBottomRight
        second.centerX = 0.15
        second.mirrored = false
        frames.append(Keyframe(t: 10, layout: second))
        XCTAssertEqual(BubbleTrack.layout(at: 5, keyframes: frames).centerX, 0.5, accuracy: 0.001)
        for i in 1...2 {
            try Data([UInt8(i)]).write(to: screen)
            let ref = try XCTUnwrap(Projects.create(screen: screen, camera: camera, duration: 10,
                                                    keyframes: frames, name: "Take", in: dir))
            XCTAssertEqual(ref.name, i == 1 ? "Take" : "Take (2)")
            XCTAssertEqual(Projects.load(ref).keyframes, frames)
            XCTAssertThrowsError(try Projects.save(ref, data: .init(keyframes: [], duration: .nan)))
            XCTAssertEqual(Projects.load(ref).keyframes, frames)
        }
    }
}
