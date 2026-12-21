import AVFoundation
import CoreImage
import AppKit

/// Position/size of the camera circle, normalized to the output video so it's
/// resolution-independent. Origin top-left; values 0…1 of the output width/height.
struct BubbleLayout: Codable, Equatable {
    var centerX: CGFloat   // 0…1 of width
    var centerY: CGFloat   // 0…1 of height (from top)
    var diameter: CGFloat  // fraction of output width
    var cornerRatio: CGFloat   // 0.5 = circle, lower = rounded rect
    var mirrored: Bool

    static let defaultBottomRight = BubbleLayout(centerX: 0.85, centerY: 0.80,
                                                 diameter: 0.18, cornerRatio: 0.5, mirrored: true)

    static func interpolate(_ a: BubbleLayout, _ b: BubbleLayout, _ f: CGFloat) -> BubbleLayout {
        func lerp(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * f }
        return BubbleLayout(centerX: lerp(a.centerX, b.centerX),
                            centerY: lerp(a.centerY, b.centerY),
                            diameter: lerp(a.diameter, b.diameter),
                            cornerRatio: f < 0.5 ? a.cornerRatio : b.cornerRatio,
                            mirrored: f < 0.5 ? a.mirrored : b.mirrored)
    }
}

/// A keyframe = a layout at a point in time (seconds). The circle moves/resizes
/// by interpolating between keyframes.
struct Keyframe: Codable, Equatable {
    var t: Double
    var layout: BubbleLayout
}

enum BubbleTrack {
    /// Layout at time `t`, interpolating between surrounding keyframes.
    static func layout(at t: Double, keyframes: [Keyframe]) -> BubbleLayout {
        guard let first = keyframes.first else { return .defaultBottomRight }
        if keyframes.count == 1 || t <= first.t { return first.layout }
        guard let last = keyframes.last else { return first.layout }
        if t >= last.t { return last.layout }
        // Dragging can generate thousands of position samples in a long take.
        var low = 0, high = keyframes.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if keyframes[mid].t <= t { low = mid } else { high = mid }
        }
        let a = keyframes[low], b = keyframes[high]
        return BubbleLayout.interpolate(a.layout, b.layout, CGFloat((t - a.t) / (b.t - a.t)))
    }
}

/// Custom compositor: draws the camera frame, masked to a circle/rounded-rect,
/// over the screen frame at the layout position.
final class PiPInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    var timeRange: CMTimeRange
    var enablePostProcessing = false
    var containsTweening = true
    var requiredSourceTrackIDs: [NSValue]?
    var passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    let screenID: CMPersistentTrackID
    let cameraID: CMPersistentTrackID
    let keyframes: [Keyframe]
    let recordingRing: Bool

    init(timeRange: CMTimeRange, screenID: CMPersistentTrackID, cameraID: CMPersistentTrackID,
         recordingRing: Bool, keyframes: [Keyframe]) {
        self.recordingRing = recordingRing
        self.timeRange = timeRange
        self.screenID = screenID
        self.cameraID = cameraID
        self.keyframes = keyframes
        self.requiredSourceTrackIDs = [NSNumber(value: screenID), NSNumber(value: cameraID)]
        super.init()
    }
}

final class PiPCompositor: NSObject, AVVideoCompositing {
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    var sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA]
    ]
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA]
    ]

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? PiPInstruction,
              let output = request.renderContext.newPixelBuffer() else {
            request.finish(with: NSError(domain: "PiP", code: -1))
            return
        }
        let size = request.renderContext.size

        var result = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
        if let screenBuf = request.sourceFrame(byTrackID: instruction.screenID) {
            result = CIImage(cvPixelBuffer: screenBuf)
        }

        if let camBuf = request.sourceFrame(byTrackID: instruction.cameraID) {
            let t = (request.compositionTime - instruction.timeRange.start).seconds
            let layout = BubbleTrack.layout(at: t, keyframes: instruction.keyframes)
            let cam = CIImage(cvPixelBuffer: camBuf)
            let masked = Self.maskedCamera(cam, layout: layout, outputSize: size,
                                           recordingRing: instruction.recordingRing)
            result = masked.composited(over: result)
        }

        ciContext.render(result, to: output)
        request.finish(withComposedVideoFrame: output)
    }

    /// Scale the camera to cover the circle (aspect-fill), mask it, and place it.
    static func maskedCamera(_ camera: CIImage, layout: BubbleLayout, outputSize size: CGSize,
                             recordingRing: Bool = false) -> CIImage {
        let d = layout.diameter * size.width                  // diameter in px
        let cx = layout.centerX * size.width
        let cyTop = layout.centerY * size.height
        let cy = size.height - cyTop                           // CI origin is bottom-left

        let camExtent = camera.extent
        guard camExtent.width > 0, camExtent.height > 0 else { return CIImage.empty() }

        // aspect-fill the camera into a d×d square
        let scale = max(d / camExtent.width, d / camExtent.height)
        var img = camera.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        if layout.mirrored {
            img = img.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
                     .transformed(by: CGAffineTransform(translationX: img.extent.width, y: 0))
        }
        // center-crop to d×d around the scaled image center
        let e = img.extent
        let cropX = e.midX - d / 2
        let cropY = e.midY - d / 2
        img = img.cropped(to: CGRect(x: cropX, y: cropY, width: d, height: d))
        // move crop origin to (0,0)
        img = img.transformed(by: CGAffineTransform(translationX: -cropX, y: -cropY))

        let bounds = CGRect(x: 0, y: 0, width: d, height: d)
        guard let mask = CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
            "inputExtent": CIVector(cgRect: bounds),
            "inputRadius": d * min(0.5, max(0, layout.cornerRatio)),
            "inputColor": CIColor.white
        ])?.outputImage?.cropped(to: bounds) else { return CIImage.empty() }

        if recordingRing {
            let width = max(1, d * 0.02)
            let inner = bounds.insetBy(dx: width, dy: width)
            if !inner.isEmpty, let inside = CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
                "inputExtent": CIVector(cgRect: inner),
                "inputRadius": max(0, d * layout.cornerRatio - width),
                "inputColor": CIColor.white
            ])?.outputImage {
                let red = CIImage(color: CIColor(red: 1, green: 0.23, blue: 0.19)).cropped(to: bounds)
                img = img.applyingFilter("CIBlendWithAlphaMask", parameters: [
                    kCIInputBackgroundImageKey: red, kCIInputMaskImageKey: inside.cropped(to: bounds)
                ])
            }
        }
        let circ = CIFilter(name: "CIBlendWithAlphaMask", parameters: [
            kCIInputImageKey: img,
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: mask
        ])!.outputImage!

        // place at the layout position (bottom-left origin)
        return circ.transformed(by: CGAffineTransform(translationX: cx - d / 2, y: cy - d / 2))
    }
}

enum PiPExporter {
    /// Compose screen + camera into one file, moving the circle along the
    /// keyframes. Audio is taken from the screen recording (mic/system).
    static func export(screen screenURL: URL, camera cameraURL: URL, keyframes: [Keyframe],
                       to output: URL, cameraLead: Double = 0, quality: RecordingQuality? = nil,
                       progress: (@MainActor @Sendable (Double) -> Void)? = nil) async throws {
        let screenAsset = AVURLAsset(url: screenURL)
        let cameraAsset = AVURLAsset(url: cameraURL)

        let comp = AVMutableComposition()
        guard let screenV = try await screenAsset.loadTracks(withMediaType: .video).first,
              let cameraV = try await cameraAsset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "PiP", code: -2, userInfo: [NSLocalizedDescriptionKey: "Missing video track"])
        }
        let screenDur = try await screenAsset.load(.duration)
        let cameraRange = try await cameraV.load(.timeRange)
        let dur = screenDur
        let range = CMTimeRange(start: .zero, duration: dur)

        let screenTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: 1)!
        let cameraTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: 2)!
        try screenTrack.insertTimeRange(range, of: screenV, at: .zero)
        let lead = CMTime(seconds: cameraLead, preferredTimescale: 60_000)
        let trim = max(.zero, lead)
        let delay = max(.zero, .zero - lead)
        let length = min(dur - delay, cameraRange.duration - trim)
        guard length.isNumeric, length > .zero else { throw RecordingError.exportFailed }
        let cameraSlice = CMTimeRange(start: cameraRange.start + trim, duration: length)
        try cameraTrack.insertTimeRange(cameraSlice, of: cameraV, at: delay)

        var audio = RecordingAudio()
        try await audio.append(screenAsset, range: range, to: comp, at: .zero)

        let outSize = try await screenV.load(.naturalSize)
        let videoComp = AVMutableVideoComposition()
        videoComp.customVideoCompositorClass = PiPCompositor.self
        videoComp.renderSize = outSize
        videoComp.frameDuration = CMTime(value: 1, timescale: CMTimeScale(quality?.fps ?? 30))
        videoComp.instructions = [PiPInstruction(timeRange: range,
                                                 screenID: screenTrack.trackID,
                                                 cameraID: cameraTrack.trackID,
                                                 recordingRing: quality != nil,
                                                 keyframes: keyframes.isEmpty
                                                    ? [Keyframe(t: 0, layout: .defaultBottomRight)]
                                                    : keyframes.sorted { $0.t < $1.t })]

        guard !FileManager.default.fileExists(atPath: output.path) else {
            throw CocoaError(.fileWriteFileExists)
        }
        let temp = output.deletingLastPathComponent().appendingPathComponent(".render-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: temp) }
        let hevc = quality?.preferHEVC == true || outSize.width * outSize.height > 9_400_000
        let preset = hevc ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        guard let export = AVAssetExportSession(asset: comp, presetName: preset) else {
            throw NSError(domain: "PiP", code: -3)
        }
        export.videoComposition = videoComp
        let monitor = Task { @MainActor in
            guard let progress else { return }
            for await state in export.states(updateInterval: 0.3) {
                guard !Task.isCancelled else { break }
                if case .exporting(let p) = state { progress(p.fractionCompleted) }
            }
        }
        defer { monitor.cancel() }
        try await export.export(to: temp, as: .mov)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temp, to: output)
    }
}
