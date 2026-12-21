import AVFoundation
import AppKit

/// One camera file per screen segment. Timing comes from the capture clocks,
/// never the visibility of a preview window in Mission Control.
@MainActor
final class BubbleTake {
    let url: URL
    let captureFrame: CGRect
    private let stopCamera: () async -> Double?
    private var events: [Keyframe]
    var screenStart: Double
    private(set) var cameraStart: Double?

    static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    init(url: URL, captureFrame: CGRect, layout: BubbleLayout, start: Double,
         stopCamera: @escaping () async -> Double?) {
        self.url = url
        self.captureFrame = captureFrame
        self.stopCamera = stopCamera
        self.screenStart = start
        self.events = [Keyframe(t: start, layout: layout)]
    }

    static func layout(frame: CGRect, in capture: CGRect, circle: Bool, mirror: Bool) -> BubbleLayout {
        BubbleLayout(centerX: (frame.midX - capture.minX) / capture.width,
                     centerY: (capture.maxY - frame.midY) / capture.height,
                     diameter: frame.width / capture.width,
                     cornerRatio: circle ? 0.5 : 26 / max(frame.width, 1), mirrored: mirror)
    }

    func update(_ layout: BubbleLayout, at time: Double) {
        guard let last = events.last, last.layout != layout, time >= last.t else { return }
        // Keep the bubble still between gestures. Interpolating over an entire
        // pause would make it drift toward the user's next drag for minutes.
        if time - last.t > 0.08 {
            events.append(Keyframe(t: time - 1.0 / 60, layout: last.layout))
        }
        events.append(Keyframe(t: time, layout: layout))
    }

    var keyframes: [Keyframe] {
        events.map { Keyframe(t: $0.t - screenStart, layout: $0.layout) }
    }

    func stop() async { cameraStart = await stopCamera() }

    func render(over screen: URL, to output: URL, quality: RecordingQuality,
                progress: @escaping @MainActor @Sendable (Double) -> Void) async throws {
        guard let cameraStart else { throw RecordingError.exportFailed }
        try await PiPExporter.export(screen: screen, camera: url, keyframes: keyframes,
                                     to: output, cameraLead: screenStart - cameraStart, quality: quality, progress: progress)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}
