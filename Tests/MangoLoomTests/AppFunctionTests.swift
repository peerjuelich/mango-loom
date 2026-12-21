import AppKit
import AVFoundation
import CoreImage
import XCTest
@testable import MangoLoom

@MainActor
final class AppFunctionTests: XCTestCase {
    func testAreaCloseAfterRecordingClearsThePickerWithoutInterceptingOtherClicks() throws {
        let model = AppModel()
        model.captureMode = .area
        model.captureRegion = CaptureRegion(displayID: 1, rect: CGRect(x: 0, y: 0, width: 500, height: 300))
        let indicator = RegionIndicatorWindow { model.dismissCaptureArea() }
        let button = indicator.closeButton
        let panel = try XCTUnwrap(button.window)
        XCTAssertTrue(indicator.ignoresMouseEvents)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(button.acceptsFirstMouse(for: nil))
        var changes: [CaptureMode] = []
        model.onCaptureModeChange = { changes.append($0) }
        for phase in [RecordingPhase.recording, .paused] {
            model.phase = phase
            indicator.setRecording(true)
            XCTAssertFalse(button.isEnabled)
            model.dismissCaptureArea()
            XCTAssertNotNil(model.captureRegion)
        }
        model.phase = .idle
        indicator.setRecording(false)
        XCTAssertTrue(button.isEnabled)
        button.performClick(nil)
        XCTAssertEqual(changes, [.fullScreen])
        XCTAssertNil(model.captureRegion)
        XCTAssertEqual(model.areaSummary, "Entire screen")
        XCTAssertFalse(panel.isVisible)
    }

    func testClosingAreaCancelsPositioningButCannotChangePendingCapture() {
        let model = AppModel()
        model.captureMode = .area
        model.captureRegion = .init(displayID: 1, rect: CGRect(x: 0, y: 0, width: 500, height: 300))
        model.isStarting = true
        model.dismissCaptureArea()
        XCTAssertNotNil(model.captureRegion)
        model.isStarting = false
        model.armed = true
        model.requestCancelArm = { [weak model] in model?.armed = false }
        model.dismissCaptureArea()
        XCTAssertFalse(model.armed)
        XCTAssertNil(model.captureRegion)
    }

    func testCloseButtonFitsOnSecondaryDisplayAndSmallSelection() {
        let visible = NSRect(x: -1400, y: 45, width: 1400, height: 855)
        let small = NSRect(x: -1400, y: 0, width: 16, height: 16)
        XCTAssertTrue(visible.contains(RegionIndicatorWindow.closeFrame(for: small, visibleFrame: visible)))
        let area = NSRect(x: -1300, y: 130, width: 960, height: 600)
        let frame = RegionIndicatorWindow.closeFrame(for: area, visibleFrame: visible)
        XCTAssertEqual(frame.maxX, area.maxX - 4)
        XCTAssertEqual(frame.maxY, area.maxY - 4)
    }

    func testBubbleAndControlsCanJoinAnotherAppsFullScreenSpace() {
        let bubble = CameraBubbleWindow(previewLayer: AVCaptureVideoPreviewLayer())
        let pill = BubbleControlsWindow(onMenu: {}, onStart: {}, onPrimary: {}, onRetake: {}, onStop: {})
        for panel in [bubble, pill] as [NSPanel] {
            XCTAssertTrue(panel.collectionBehavior.contains([.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary]))
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            XCTAssertFalse(panel.hidesOnDeactivate)
            XCTAssertFalse(panel.canBecomeKey)
        }
        XCTAssertGreaterThan(pill.level.rawValue, bubble.level.rawValue)
        let model = AppModel()
        XCTAssertFalse(model.wantsCameraBubble)
        model.armed = true
        XCTAssertTrue(model.wantsCameraBubble)
        model.armed = false
        for phase in [RecordingPhase.recording, .paused] {
            model.phase = phase
            XCTAssertTrue(model.wantsCameraBubble)
        }
        model.bubbleEnabled = false
        XCTAssertFalse(model.wantsCameraBubble)
        model.phase = .idle
        model.bubbleEnabled = true
        XCTAssertFalse(model.wantsCameraBubble)
    }

    func testRegionMustStillFitTheSelectedDisplay() {
        let region = CaptureRegion(displayID: 7, rect: CGRect(x: 40, y: 60, width: 800, height: 600))
        XCTAssertTrue(region.fits(display: 7, width: 1280, height: 720))
        XCTAssertFalse(region.fits(display: 8, width: 1280, height: 720))
        XCTAssertFalse(region.fits(display: 7, width: 800, height: 720))
    }

    func testMeetingAndCameraSettingsControlEditing() {
        let model = AppModel()
        model.editableMode = true
        XCTAssertFalse(model.shouldRecordEditable)
        model.selectedCameraID = "demo"
        XCTAssertTrue(model.shouldRecordEditable)
        model.meetingMode = true
        XCTAssertFalse(model.shouldRecordEditable)
        model.meetingMode = false
        model.cameraAccessDenied = true
        XCTAssertFalse(model.shouldRecordEditable)
        model.cameraAccessDenied = false
        model.bubbleEnabled = false
        XCTAssertFalse(model.shouldRecordEditable)
    }

    func testPreferredMicAndNotes() {
        let wireless = CaptureDeviceInfo(id: "1", name: "Wireless")
        let usb = CaptureDeviceInfo(id: "2", name: "USB microphone", isWiredUSB: true)
        let dji = CaptureDeviceInfo(id: "3", name: "DJI Mic", isWiredUSB: true)
        XCTAssertNil(Devices.preferredMic(from: [wireless]))
        XCTAssertEqual(Devices.preferredMic(from: [wireless, usb]), usb)
        XCTAssertEqual(Devices.preferredMic(from: [usb, dji]), dji)
        let suite = "MangoLoomTests.notes.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        var visibility: [Bool] = []
        model.onNotesVisibleChange = { visibility.append($0) }
        model.notesText = "Read **this**"
        model.notesVisible = true
        model.notesVisible = false
        XCTAssertEqual(visibility, [true, false])
        XCTAssertEqual(model.notesText, "Read **this**")
    }

    func testTeleprompterResizePreservesPositionAndRestarts() {
        let view = TeleprompterView(frame: NSRect(x: 0, y: 0, width: 720, height: 260))
        view.setScript(String(repeating: "Hello world.\n", count: 40))
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.step(160))
        let position = view.progress
        XCTAssertGreaterThan(position, 0)
        view.setFontSize(48)
        view.setMirror(true)
        XCTAssertEqual(view.progress, position, accuracy: 0.01)
        XCTAssertFalse(view.step(100000))
        XCTAssertEqual(view.progress, 1)
        view.scrollToTop()
        XCTAssertEqual(view.progress, 0)
    }

    func testEditorControlsUpdateKeyframes() {
        let dir = makeTempDir()
        let preview = EditorPreviewView(screenURL: dir.appendingPathComponent("screen.mov"),
                                        cameraURL: dir.appendingPathComponent("cam.mov"), keyframes: [])
        preview.duration = 10
        preview.seek(to: 4)
        preview.setShape(circle: false)
        preview.setDiameter(0.25)
        preview.setMirror(false)
        XCTAssertEqual(preview.keyframes.count, 2)
        XCTAssertEqual(preview.keyframes.last?.layout.cornerRatio, 0.2)
        XCTAssertEqual(preview.keyframes.last?.layout.diameter, 0.25)
        XCTAssertEqual(preview.keyframes.last?.layout.mirrored, false)
        preview.deleteNearestKeyframe()
        preview.deleteNearestKeyframe()
        XCTAssertEqual(preview.keyframes.count, 1)
    }

    func testRoundedCameraMaskIsDifferentFromCircle() {
        let size = CGSize(width: 100, height: 100)
        let rect = CGRect(origin: .zero, size: size)
        let image = CIImage(color: .white).cropped(to: rect)
        let context = CIContext(options: [.useSoftwareRenderer: true])
        func alpha(_ ratio: CGFloat, x: CGFloat, y: CGFloat) -> UInt8 {
            let layout = BubbleLayout(centerX: 0.5, centerY: 0.5, diameter: 1, cornerRatio: ratio, mirrored: true)
            let masked = PiPCompositor.maskedCamera(image, layout: layout, outputSize: size)
            var pixel = [UInt8](repeating: 0, count: 4)
            context.render(masked, toBitmap: &pixel, rowBytes: 4,
                           bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
            return pixel[3]
        }
        XCTAssertGreaterThan(alpha(0.5, x: 50, y: 50), 245)
        XCTAssertLessThan(alpha(0.5, x: 10, y: 10), 10)
        XCTAssertGreaterThan(alpha(0.2, x: 10, y: 10), 245)
    }

    func testCancelTranscriptionAndSubtitleCorrections() {
        let t = TranscribeModel()
        t.phase = .running
        t.currentURL = URL(fileURLWithPath: "/tmp/fixture.mov")
        t.rawSubtitles = "1\n00:00:01,000 --> 00:00:02,000\nWord 1\n\n"
        t.corrections = "1 = one\nWord = Text"
        XCTAssertEqual(t.subtitles, "1\n00:00:01,000 --> 00:00:02,000\nText one\n\n")
        let run = t.runID
        var cancelled = false
        t.onCancel = { cancelled = true }
        t.cancel()
        XCTAssertTrue(cancelled)
        XCTAssertEqual(t.phase, .idle)
        XCTAssertNotEqual(run, t.runID)
        XCTAssertNil(t.currentURL)
        XCTAssertEqual(t.subtitles, "")
    }

    func testInvalidUploadResponsesAreRejectedBeforeReadingParts() {
        func valid(_ size: Int64, _ part: Int64, _ count: Int, _ have: [Int]) -> Bool {
            ShareCoordinator.validParts(size: size, localSize: 100, partSize: part, count: count, received: have)
        }
        XCTAssertTrue(valid(100, 30, 4, [1, 4]))
        XCTAssertFalse(valid(100, 0, 4, []))
        XCTAssertFalse(valid(100, 30, 0, []))
        XCTAssertFalse(valid(100, 30, 4, [5]))
        XCTAssertFalse(valid(100, 30, 4, [0]))
        XCTAssertFalse(valid(101, 30, 4, []))
        XCTAssertFalse(valid(100, .max, .max, []))
        XCTAssertNil(ShareServerAddress.watchURL("file:///tmp/fixture.mov"))
        XCTAssertNil(ShareServerAddress.watchURL("relative/path"))
        XCTAssertNotNil(ShareServerAddress.watchURL("https://share.example.com/v/example"))
    }

    func testUpdaterRecognizesOfficialReleaseAndRejectsIncompleteResponse() throws {
        let release = #"{"tag_name":"v1.17-b44","assets":[{"name":"Mango-Loom.dmg","browser_download_url":"https://github.com/peerjuelich/mango-loom-updates/releases/download/v1.17-b44/Mango-Loom.dmg"}]}"#
        let info = try Updater.releaseInfo(Data(release.utf8))
        XCTAssertEqual(info.build, 44)
        XCTAssertEqual(info.version, "1.17")
        XCTAssertNil(Updater.buildNumber(from: "v1.0-b23oops"))
        XCTAssertThrowsError(try Updater.releaseInfo(Data(#"{"tag_name":"v2-b45","assets":[]}"#.utf8)))
        XCTAssertThrowsError(try Updater.releaseInfo(Data(release.replacingOccurrences(of: "github.com", with: "example.org").utf8)))
        XCTAssertFalse(Updater.verifyTeam(makeTempDir()))
    }

    func testUpdateStagingFailureLeavesExistingBundleThenValidSwapWorks() throws {
        let root = makeTempDir()
        let dest = root.appendingPathComponent("Test $App.app")
        let source = root.appendingPathComponent("New App.app")
        let fm = FileManager.default
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        try Data([1]).write(to: dest.appendingPathComponent("version"))
        // No app is launched. Only the copy and rename steps run on dummy directories.
        func swap() throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", Updater.swapCommands, "test-swap", source.path, dest.path]
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        XCTAssertNotEqual(try swap(), 0)
        XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent("version")), Data([1]))
        try fm.createDirectory(at: source, withIntermediateDirectories: false)
        try Data([2]).write(to: source.appendingPathComponent("version"))
        XCTAssertEqual(try swap(), 0)
        XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent("version")), Data([2]))
    }
}
