import AVFoundation
import Foundation

/// Re-encodes a recording into the MP4 that gets uploaded for a share link:
/// H.264 High at a fixed average bitrate (so the size is predictable and stays
/// under the server cap), scaled to fit 1920×1080, all audio tracks mixed into
/// one AAC track, and fast-start so browsers can begin playing immediately.
enum WebTranscoder {
    /// Output bitrate for a given output size: ~3.5 Mbps at 1080p, ~1.6 Mbps
    /// at 720p. Screen content compresses well; this stays sharp for text.
    static func videoBitrate(width: Int, height: Int) -> Int {
        min(4_000_000, max(1_000_000, Int(Double(width * height) * 1.7)))
    }

    static let audioBitrate = 128_000

    /// Largest output: 1080p, or 720p for the smaller fallback pass.
    enum Bound: Sendable {
        case p1080, p720
        var long: CGFloat { self == .p1080 ? 1920 : 1280 }
        var short: CGFloat { self == .p1080 ? 1080 : 720 }
    }

    /// Share copies are capped at 30 fps: half the data of a 60 fps recording
    /// on busy content, and indistinguishable for screen content in a browser.
    static let maxFPS: Double = 30

    /// Fit `size` (already rotated for display) inside the bound — portrait
    /// too — never upscaling. Even dimensions (H.264 requirement).
    static func outputSize(for size: CGSize, bound: Bound = .p1080) -> (width: Int, height: Int) {
        let w = max(2, abs(size.width)), h = max(2, abs(size.height))
        let long = max(w, h), short = min(w, h)
        let scale = min(1, bound.long / long, bound.short / short)
        func even(_ v: CGFloat) -> Int { max(2, Int((v * scale / 2).rounded()) * 2) }
        return (even(w), even(h))
    }

    /// Bytes the web MP4 will roughly take — used for the disk-space check.
    static func estimatedBytes(duration: Double, displaySize: CGSize) -> Int64 {
        let o = outputSize(for: displaySize)
        let bps = Double(videoBitrate(width: o.width, height: o.height) + audioBitrate)
        return Int64(duration * bps / 8 * 1.05)
    }

    static func run(asset: AVAsset, video: AVAssetTrack, audio: [AVAssetTrack], duration: CMTime,
                    naturalSize: CGSize, transform: CGAffineTransform, bound: Bound = .p1080, to url: URL,
                    progress: @escaping @Sendable (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: url)
        let display = naturalSize.applying(transform)
        let rotated = abs(abs(display.width) - naturalSize.width) > 1   // 90°/270°
        let out = outputSize(for: display, bound: bound)
        // Writer dimensions are pre-transform (the transform is stored in the file).
        let encW = rotated ? out.height : out.width
        let encH = rotated ? out.width : out.height

        let reader = try AVAssetReader(asset: asset)
        let vOut = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        vOut.alwaysCopiesSampleData = false
        guard reader.canAdd(vOut) else { throw MP4ExportError.exportFailed("couldn't read the video track") }
        reader.add(vOut)

        var aOut: AVAssetReaderAudioMixOutput?
        if !audio.isEmpty {
            let mix = AVAssetReaderAudioMixOutput(audioTracks: audio, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            guard reader.canAdd(mix) else { throw MP4ExportError.exportFailed("couldn't read the audio") }
            reader.add(mix)
            aOut = mix
        }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let bitrate = videoBitrate(width: out.width, height: out.height)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoMaxKeyFrameIntervalDurationKey: 2,
            AVVideoAllowFrameReorderingKey: true,
        ]
        func settings(_ c: [String: Any]) -> [String: Any] {
            [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: encW, AVVideoHeightKey: encH,
             AVVideoScalingModeKey: AVVideoScalingModeResizeAspect, AVVideoCompressionPropertiesKey: c]
        }
        // Hard ceiling (1.5× average over any 1 s window) where the encoder
        // supports it, so busy scenes can't balloon the upload.
        var limited = compression
        limited["DataRateLimits"] = [bitrate * 3 / 16, 1]   // [bytes, seconds]
        if writer.canApply(outputSettings: settings(limited), forMediaType: .video) { compression = limited }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: settings(compression))
        vIn.transform = transform
        vIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(vIn) else { throw MP4ExportError.exportFailed("couldn't set up the H.264 encoder") }
        writer.add(vIn)

        var aIn: AVAssetWriterInput?
        if aOut != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: audioBitrate,
            ])
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw MP4ExportError.exportFailed("couldn't encode the audio") }
            writer.add(input)
            aIn = input
        }

        guard reader.startReading() else {
            throw MP4ExportError.exportFailed(reader.error?.localizedDescription ?? "couldn't read the recording")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw MP4ExportError.exportFailed(writer.error?.localizedDescription ?? "couldn't write the MP4")
        }
        writer.startSession(atSourceTime: .zero)

        let pump = Pump(reader: reader, writer: writer, total: max(0.001, duration.seconds), progress: progress)
        try await withTaskCancellationHandler {
            try await pump.run(pairs: [(vOut, vIn)] + ((aOut != nil && aIn != nil) ? [(aOut!, aIn!)] : []))
        } onCancel: {
            pump.cancel()
        }
        if pump.isCancelled {
            writer.cancelWriting()
            throw MP4ExportError.cancelled
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw MP4ExportError.exportFailed(reader.error?.localizedDescription ?? "the recording couldn't be read")
        }
        await writer.finishWriting()
        if writer.status != .completed {
            throw MP4ExportError.exportFailed(writer.error?.localizedDescription ?? "the MP4 couldn't be written")
        }
    }

    /// Feeds each reader output into its writer input on its own queue, so the
    /// writer can interleave audio and video as it needs.
    private final class Pump: @unchecked Sendable {
        let reader: AVAssetReader
        let writer: AVAssetWriter
        let total: Double
        let progress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var cancelled = false

        init(reader: AVAssetReader, writer: AVAssetWriter, total: Double, progress: @escaping @Sendable (Double) -> Void) {
            self.reader = reader; self.writer = writer; self.total = total; self.progress = progress
        }

        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

        func cancel() {
            lock.lock(); cancelled = true; lock.unlock()
            reader.cancelReading()
        }

        func run(pairs: [(AVAssetReaderOutput, AVAssetWriterInput)]) async throws {
            await withTaskGroup(of: Void.self) { group in
                for (i, (output, input)) in pairs.enumerated() {
                    let isVideo = i == 0
                    group.addTask { await self.drain(output, into: input, isVideo: isVideo) }
                }
            }
        }

        // Each channel belongs to one serial queue for its entire lifetime.
        private final class Channel: @unchecked Sendable {
            let output: AVAssetReaderOutput
            let input: AVAssetWriterInput
            var finished = false
            var lastKept = -Double.infinity
            init(_ output: AVAssetReaderOutput, _ input: AVAssetWriterInput) {
                self.output = output
                self.input = input
            }
        }

        private func drain(_ output: AVAssetReaderOutput, into input: AVAssetWriterInput, isVideo: Bool) async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let queue = DispatchQueue(label: "mangoloom.webtranscode.\(input.mediaType.rawValue)")
                let channel = Channel(output, input)
                let minGap = 1 / WebTranscoder.maxFPS - 0.002
                input.requestMediaDataWhenReady(on: queue) {
                    guard !channel.finished else { return }
                    let input = channel.input
                    while input.isReadyForMoreMediaData {
                        if self.isCancelled || self.writer.status == .failed {
                            channel.finished = true; input.markAsFinished(); done.resume(); return
                        }
                        guard let buffer = channel.output.copyNextSampleBuffer() else {
                            channel.finished = true; input.markAsFinished(); done.resume(); return
                        }
                        if isVideo {
                            let t = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                            if t.isFinite { self.progress(min(0.99, max(0, t / self.total))) }
                            // Drop frames above 30 fps (60 fps recordings → every other frame).
                            if t.isFinite, t - channel.lastKept < minGap { continue }
                            channel.lastKept = t
                        }
                        if !input.append(buffer) {
                            channel.finished = true; input.markAsFinished(); done.resume(); return
                        }
                    }
                }
            }
        }
    }
}
