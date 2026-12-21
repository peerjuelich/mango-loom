import AVFoundation
import CoreImage
import XCTest
@testable import MangoLoom

@MainActor
final class BubbleTakeTests: XCTestCase {
    let frame = CGRect(x: -1200, y: 100, width: 960, height: 540)
    let right = BubbleLayout(centerX: 0.85, centerY: 0.32, diameter: 0.14, cornerRatio: 0.5, mirrored: true)
    let left = BubbleLayout(centerX: 0.25, centerY: 0.4, diameter: 0.14, cornerRatio: 0.5, mirrored: true)
    let params = SegmentParams(micID: nil, systemAudio: true, bubbleEnabled: true, region: nil, quality: .high)

    func testLayoutUsesCropOriginAndWaitsForDrag() {
        let rect = CGRect(x: -1030, y: 374, width: 140, height: 140)
        let layout = BubbleTake.layout(frame: rect, in: frame, circle: false, mirror: false)
        XCTAssertEqual(layout.centerX, 0.25)
        XCTAssertEqual(layout.centerY, 196.0 / 540, accuracy: 0.001)
        XCTAssertEqual(layout.diameter, 140.0 / 960, accuracy: 0.001)
        XCTAssertFalse(layout.mirrored)
        let take = BubbleTake(url: makeTempDir(), captureFrame: frame, layout: right, start: 99) { nil }
        take.screenStart = 100
        take.update(left, at: 112)
        XCTAssertEqual(BubbleTrack.layout(at: 11.9, keyframes: take.keyframes), right)
        XCTAssertEqual(BubbleTrack.layout(at: 12.5, keyframes: take.keyframes), left)
    }

    func testPauseRetakeResumeAndDiscardOwnSeparateCameraFiles() async throws {
        let dir = makeTempDir()
        let source = try await SyntheticRecording.make(in: dir,
            .init(width: 320, height: 180, seconds: 0.5, fps: 30, audioTrackCount: 0))
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir) { _, url in
            try FileManager.default.copyItem(at: source, to: url)
        })
        var files: [URL] = []
        var stops = 0
        recorder.startBubble = { [self] url, _ in
            files.append(url)
            do { try FileManager.default.copyItem(at: source, to: url) } catch { XCTFail(error.localizedDescription) }
            return BubbleTake(url: url, captureFrame: frame, layout: left, start: 10) {
                stops += 1
                return 10
            }
        }
        var saved: URL?
        recorder.onFinished = { saved = $0 }
        await recorder.start(params)
        await recorder.pause()
        let first = try XCTUnwrap(files.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        await recorder.retakeLast()
        await recorder.pause()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        await recorder.resume()
        await recorder.finish()
        XCTAssertEqual(stops, 3)
        XCTAssertEqual(files.count, 3)
        let movie = AVURLAsset(url: try XCTUnwrap(saved))
        let duration = try await movie.load(.duration).seconds
        XCTAssertEqual(duration, 1, accuracy: 0.06)
        await recorder.start(params)
        await recorder.discard()
        XCTAssertEqual(stops, 4)
        XCTAssertTrue(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertTrue(RecordingController.pendingSessions(in: dir).isEmpty)
    }

    func testLowDiskKeepsScreenAndRemovesUncroppedCamera() async throws {
        let dir = makeTempDir()
        let source = try await SyntheticRecording.make(in: dir,
            .init(width: 320, height: 180, seconds: 1, fps: 30, audioTrackCount: 0))
        var free = Int64.max
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir,
            availableBytes: { free }) { _, url in try FileManager.default.copyItem(at: source, to: url) })
        recorder.startBubble = { [self] url, _ in
            do { try FileManager.default.copyItem(at: source, to: url) } catch { XCTFail(error.localizedDescription) }
            return BubbleTake(url: url, captureFrame: frame, layout: right, start: 100) { 100 }
        }
        var saved: URL?
        var status = ""
        recorder.onFinished = { saved = $0 }
        recorder.onPhaseChange = { _, message in status = message }
        await recorder.start(params)
        let take = try XCTUnwrap(recorder.currentBubble)
        free = 0
        await recorder.finish()
        XCTAssertTrue(status.contains("camera could not be included"))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(saved)), try Data(contentsOf: source))
        XCTAssertFalse(FileManager.default.fileExists(atPath: take.url.path))
    }

    func testCrashRecoveryNeverPublishesCameraOrUnfinishedRender() throws {
        let dir = makeTempDir()
        let session = dir.appendingPathComponent(".incoming-test")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: false)
        for name in [".camera-\(UUID()).mov", ".render-\(UUID()).mov", "segment-1.mov"] {
            try Data(repeating: name.hasPrefix(".") ? 0 : 1, count: 8192)
                .write(to: session.appendingPathComponent(name))
        }
        XCTAssertEqual(RecordingController.recoverOrphans([session], destination: dir), 0)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(files.first)), Data(repeating: 1, count: 8192))
    }

    func testCameraStaysInMovieWithoutAnyVisibleWindow() async throws {
        let dir = makeTempDir()
        let screen: URL, camera: URL, times: [Double], moveAt: Double
        if let source = ProcessInfo.processInfo.environment["MANGO_BUBBLE_SCREEN"],
           let green = ProcessInfo.processInfo.environment["MANGO_BUBBLE_GREEN"] {
            screen = URL(fileURLWithPath: source)
            camera = URL(fileURLWithPath: green)
            times = [0.5, 7.5, 8.2, 8.6, 9.1, 10.5, 14.6, 15.5, 16.5, 17.5, 18.5, 19.2]
            moveAt = 10
        } else {
            screen = try await SyntheticRecording.make(in: dir, name: "desktop.mov",
                .init(width: 480, height: 270, seconds: 2, fps: 60, audioTrackCount: 2))
            camera = try await SyntheticRecording.make(in: dir, name: "green.mov",
                .init(width: 160, height: 90, seconds: 2.5, fps: 30, audioTrackCount: 0, greenScreen: true))
            times = [0.1, 0.5, 0.9, 1.2, 1.6, 1.9]
            moveAt = 1
        }
        let recorder = RecordingController(fileCapture: .init(staging: dir, destination: dir) { _, url in
            try FileManager.default.copyItem(at: screen, to: url)
        })
        var saved: URL?
        recorder.onFinished = { saved = $0 }
        recorder.startBubble = { [self] url, _ in
            do { try FileManager.default.copyItem(at: camera, to: url) } catch { XCTFail(error.localizedDescription) }
            return BubbleTake(url: url, captureFrame: frame, layout: right, start: 100) { 99.75 }
        }
        await recorder.start(params)
        let take = try XCTUnwrap(recorder.currentBubble)
        take.update(left, at: 100 + moveAt)
        await recorder.finish()
        XCTAssertFalse(FileManager.default.fileExists(atPath: take.url.path))
        let input = AVURLAsset(url: screen)
        let output = AVURLAsset(url: try XCTUnwrap(saved))
        let before = try await input.load(.duration).seconds
        let after = try await output.load(.duration).seconds
        XCTAssertEqual(before, after, accuracy: 0.06)
        let audio = try await output.loadTracks(withMediaType: .audio)
        let originalAudio = try await input.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, originalAudio.count)
        let tracks = try await output.loadTracks(withMediaType: .video)
        let fps = try await XCTUnwrap(tracks.first).load(.nominalFrameRate)
        XCTAssertEqual(fps, 60, accuracy: 1)
        let gen = AVAssetImageGenerator(asset: output)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
        let context = CIContext()
        for t in times {
            let (image, _) = try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600))
            let layout = t < moveAt ? right : left
            let x = CGFloat(image.width) * layout.centerX
            let y = CGFloat(image.height) * (1 - layout.centerY)
            var rgba = [UInt8](repeating: 0, count: 4)
            context.render(CIImage(cgImage: image), toBitmap: &rgba, rowBytes: 4,
                           bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
            XCTAssertTrue(rgba[1] > 180 && rgba[0] < 80 && rgba[2] < 80, "Missing camera at \(t) s, pixel \(rgba)")
        }
    }
}
