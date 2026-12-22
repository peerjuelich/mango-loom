import AppKit
import SwiftUI
import XCTest
@testable import MangoLoom

/// Renders the new Library preview / sharing UI offscreen to PNGs, so it can be
/// looked at without launching the app. Off by default:
///   MANGO_RENDER_UI=/some/dir swift test --filter UIRenderTests
@MainActor
final class UIRenderTests: XCTestCase {
    func testRenderSharingUI() async throws {
        guard let out = ProcessInfo.processInfo.environment["MANGO_RENDER_UI"] else {
            throw XCTSkip("set MANGO_RENDER_UI=<dir> to render")
        }
        let outDir = URL(fileURLWithPath: out, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let dir = makeTempDir()
        let suite = "MangoLoomTests.ui.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let server = FakeShareServer()
        let share = ShareCoordinator(store: ShareStore(directory: dir.appendingPathComponent("state"),
                                                       cacheDirectory: dir.appendingPathComponent("cache")),
                                     defaults: defaults,
                                     makeAPI: { _ in FakeShareAPI(server: server) },
                                     copyToClipboard: { _ in })
        share.retryBackoff = { _ in 0 }
        let library = LibraryModel()
        let saver = MP4SaveController()

        var o = SyntheticRecording.Options(); o.seconds = 2
        let rec = try await SyntheticRecording.make(in: dir.appendingPathComponent("rec"), name: "Mango Loom 2026-11-29 at 14.02.11.mov", o)
        let item = Recording(url: rec, date: Date())
        library.durations[rec] = "0:02"
        func detail() -> some View {
            RecordingDetailView(recording: item, library: library, saver: saver, share: share).padding(20).frame(width: 760)
        }

        // 1. Fresh: sharing not set up.
        try await render(detail(), "1-detail-not-configured", outDir)

        // 2. Configured, idle (consent text).
        share.serverAddress = "https://share.example.com"
        try await render(detail(), "2-detail-consent", outDir)

        try await render(PrivateShareSheet(share: share, recording: rec), "14-private-link", outDir)

        // 3. Save as MP4 done + link ready.
        saver.export(rec, to: dir.appendingPathComponent("Mango Loom 2026-11-29 at 14.02.11.mp4"))
        for _ in 0..<200 { if case .exporting = saver.phase(for: rec) { try await Task.sleep(nanoseconds: 50_000_000) } else if case .idle = saver.phase(for: rec) { try await Task.sleep(nanoseconds: 50_000_000) } else { break } }
        await share.shareAndWait(rec, access: testAccess)
        try await render(detail(), "3-detail-saved-and-shared", outDir)

        // 4. Upload failure message.
        let rec2 = try await SyntheticRecording.make(in: dir.appendingPathComponent("rec2"), name: "Mango Loom failed upload.mov", o)
        await server.setFailures([1: 99])
        share.maxPartAttempts = 1
        await share.shareAndWait(rec2, access: testAccess)
        try await render(RecordingDetailView(recording: Recording(url: rec2, date: Date()), library: library, saver: saver, share: share)
            .padding(20).frame(width: 760), "4-detail-upload-failed", outDir)

        // 5. Shared Links pane + 6. Settings ▸ Sharing.
        await share.refreshLinks()
        try await render(SharedLinksPane(share: share).frame(width: 760, height: 360), "5-shared-links", outDir)
        await share.testConnection()
        try await render(SharingSettingsSection(share: share).padding(20).frame(width: 600), "6-settings-sharing", outDir)
    }

    func testRenderPermissionWarnings() async throws {
        guard let out = ProcessInfo.processInfo.environment["MANGO_RENDER_UI"] else {
            throw XCTSkip("set MANGO_RENDER_UI=<dir> to render")
        }
        let model = AppModel()
        model.screenAccessMissing = true
        model.micAccessDenied = true
        model.statusMessage = "Screen Recording is off for Mango Loom — turn it on in System Settings ▸ Privacy & Security ▸ Screen Recording, then quit and reopen Mango Loom."
        try await render(ControlPanelView(model: model).frame(width: 380), "7-record-permissions",
                         URL(fileURLWithPath: out, isDirectory: true))
    }

    func testRenderAreaCloseButton() throws {
        guard let out = ProcessInfo.processInfo.environment["MANGO_RENDER_UI"] else {
            throw XCTSkip("set MANGO_RENDER_UI=<dir> to render")
        }
        let dir = URL(fileURLWithPath: out, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let indicator = RegionIndicatorWindow {}
        let area = NSRect(x: 0, y: 0, width: 420, height: 180)
        indicator.setFrame(area, display: false)
        let button = indicator.closeButton
        let frame = RegionIndicatorWindow.closeFrame(for: area, visibleFrame: area)
        button.window?.setFrame(frame, display: false)
        XCTAssertEqual(button.bounds.size, frame.size)
        let view = try XCTUnwrap(indicator.contentView)
        let sample = NSImage(size: area.size, flipped: false) { _ in
            view.displayIgnoringOpacity(view.bounds, in: NSGraphicsContext.current!)
            NSGraphicsContext.saveGraphicsState()
            let offset = NSAffineTransform()
            offset.translateX(by: frame.minX, yBy: frame.minY)
            offset.concat()
            button.displayIgnoringOpacity(button.bounds, in: NSGraphicsContext.current!)
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(sample.tiffRepresentation)))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: dir.appendingPathComponent("11-recording-area.png"))
    }

    func testRenderSmallWindowAndLiveControls() async throws {
        guard let out = ProcessInfo.processInfo.environment["MANGO_RENDER_UI"] else {
            throw XCTSkip("set MANGO_RENDER_UI=<dir> to render")
        }
        let dir = URL(fileURLWithPath: out, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let transcript = TranscribeModel()
        transcript.fileName = "Mango Loom recording"
        transcript.availableLocales = [.current]
        transcript.rawTranscript = "The quick brown fox jumps over the lazy dog."
        transcript.rawSubtitles = "1\n00:00:00,000 --> 00:00:03,000\nThe quick brown fox jumps over the lazy dog.\n\n"
        transcript.rebuildTranscript()
        transcript.phase = .done
        try await render(TranscribePane(model: transcript).frame(width: 560, height: 480), "8-transcript", dir)
        let meeting = Transcriber.meetingTranscript([
            .init(start: 0, duration: 3, text: "Wir fahren morgen nach Berlin.", speaker: "Speaker 1", language: "de"),
            .init(start: 4, duration: 3, text: "I’ll book the tickets.", speaker: "Speaker 2", language: "en"),
            .init(start: 8, duration: 3, text: "Danke, bis morgen!", speaker: "Speaker 1", language: "de"),
            .init(start: 12, duration: 2, text: "See you there.", speaker: "Speaker 2", language: "en")
        ])
        transcript.currentURL = URL(fileURLWithPath: "/tmp/preview.mov")
        transcript.rawWords = meeting.words
        transcript.rawSubtitles = meeting.srt
        transcript.rawTranscript = meeting.text
        transcript.includeTimestamps = true
        transcript.setSpeakers(.init(other: ["Speaker 1": "Me", "Speaker 2": "Timon"]))
        try await render(TranscribePane(model: transcript).frame(width: 560, height: 480), "14-speakers", dir)
        let preview = meeting.words + [
            Transcriber.Segment(start: 15, duration: 0.7, text: "Yes", speaker: "Speaker 3"),
            Transcriber.Segment(start: 17, duration: 3, text: "See you tomorrow", speaker: "Speaker 4")
        ]
        let labels = MeetingSpeakers(other: ["Speaker 1": "Me", "Speaker 2": "Timon",
                                            "Speaker 3": "Me", "Speaker 4": "Timon"])
        let references = ["Speaker 1": VoicePrint(vector: [1, 0], seconds: 3),
                          "Speaker 2": VoicePrint(vector: [0, 1], seconds: 4),
                          "Speaker 4": VoicePrint(vector: [0, 1], seconds: 3)]
        try await render(SpeakerEditor(names: labels, movie: transcript.currentURL,
                                       samples: VoiceSample.examples(preview),
                                       timeline: preview.map(VoiceSample.init),
                                       voices: references) { _ in }, "15-names", dir)
        try await render(VoiceSaveReview(roles: ["Speaker 1", "Speaker 3", "Speaker 4"],
                                         names: labels,
                                         outcomes: ["Speaker 1": .added, "Speaker 3": .duplicate,
                                                    "Speaker 4": .mismatch],
                                         movie: transcript.currentURL, samples: VoiceSample.examples(preview),
                                         edit: {}).padding(24).frame(width: 625), "16-profile-review", dir)
        let m = AppModel()
        m.cameras = [.init(id: "demo", name: "Test camera")]
        m.selectedCameraID = "demo"
        try await render(ControlPanelView(model: m, embedded: true).frame(width: 560, height: 480), "9-record", dir)
        m.meetingMode = true
        try await render(ControlPanelView(model: m, embedded: true).frame(width: 560, height: 480), "12-meeting", dir)
        try await render(DiagnosticsPane(), "13-report", dir)
        m.meetingMode = false
        m.phase = .paused
        m.clipCount = 2
        m.elapsed = 125
        m.statusMessage = "Paused"
        try await render(ControlPanelView(model: m, embedded: true).frame(width: 560), "10-paused", dir)
    }

    private func render<V: View>(_ view: V, _ name: String, _ dir: URL) async throws {
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: NSSize(width: max(size.width, 100), height: max(size.height, 100)))
        // Offscreen, never ordered front: nothing is shown and nothing is activated.
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 400_000_000)
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: dir.appendingPathComponent("\(name).png"))
        window.contentView = nil
    }
}
