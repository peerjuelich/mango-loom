import AVFoundation
import CoreVideo
import Foundation
import XCTest

/// Builds small, realistic stand-ins for real recordings: a .mov with an HEVC
/// or H.264 video track (moving pattern, 60 fps, like ScreenCaptureKit output)
/// and AAC audio made from macOS `say` — so export and transcription tests run
/// headless, without screen-recording permission or a microphone.
enum SyntheticRecording {
    static let speech = "The quick brown fox jumps over the lazy dog."   // ~2.7 s, fits the 4 s default

    struct Options {
        var width = 1280
        var height = 720
        var seconds = 4.0
        var fps = 60
        var codec: AVVideoCodecType = .hevc
        var speechAudio = true
        var audioTrackCount = 1
        /// Fast vertical scroll through a dense random texture — a realistic
        /// worst case for screen content (scrolling a detailed page/photo).
        var noisy = false
        var greenScreen = false
    }

    static func make(in dir: URL, name: String = "Mango Loom test.mov", _ o: Options = Options()) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let videoOnly = dir.appendingPathComponent("video-only-\(UUID().uuidString).mov")
        try await writeVideo(to: videoOnly, o)
        let out = dir.appendingPathComponent(name)
        try? fm.removeItem(at: out)
        guard o.speechAudio, o.audioTrackCount > 0 else {
            try fm.moveItem(at: videoOnly, to: out)
            return out
        }
        let aac = try makeSpeechAAC(in: dir)
        // Mux: video + N audio tracks into one .mov (passthrough, no re-encode).
        let comp = AVMutableComposition()
        let vAsset = AVURLAsset(url: videoOnly)
        let aAsset = AVURLAsset(url: aac)
        let vTrack = try await vAsset.loadTracks(withMediaType: .video)[0]
        let aTrack = try await aAsset.loadTracks(withMediaType: .audio)[0]
        let dur = try await vAsset.load(.duration)
        let aDur = try await aAsset.load(.duration)
        let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try cv.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: vTrack, at: .zero)
        for _ in 0 ..< o.audioTrackCount {
            let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
            try ca.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(dur, aDur)), of: aTrack, at: .zero)
        }
        let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough)!
        try await export.export(to: out, as: .mov)
        try? fm.removeItem(at: videoOnly)
        return out
    }

    /// Speech rendered by `say`, encoded to AAC (what a real mic track is).
    static func makeSpeechAAC(in dir: URL, text: String = speech, voice: String? = nil) throws -> URL {
        let aiff = dir.appendingPathComponent("speech-\(UUID().uuidString).aiff")
        let m4a = dir.appendingPathComponent("speech-\(UUID().uuidString).m4a")
        try run("/usr/bin/say", (voice.map { ["-v", $0] } ?? []) + ["-o", aiff.path, text])
        try run("/usr/bin/afconvert", ["-f", "m4af", "-d", "aac@48000", aiff.path, m4a.path])
        return m4a
    }

    private static func run(_ exe: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "SyntheticRecording", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(exe) failed"])
        }
    }

    private static func writeVideo(to url: URL, _ o: Options) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: o.codec,
            AVVideoWidthKey: o.width,
            AVVideoHeightKey: o.height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: o.width,
            kCVPixelBufferHeightKey as String: o.height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? NSError(domain: "SyntheticRecording", code: 1) }
        writer.startSession(atSourceTime: .zero)
        let frames = Int(o.seconds * Double(o.fps))
        var texture = Data()
        if o.noisy {
            texture = Data(count: o.width * 4 * o.height * 2)
            texture.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        }
        for i in 0 ..< frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            guard let pool = adaptor.pixelBufferPool else { throw NSError(domain: "SyntheticRecording", code: 2) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let pb else { throw NSError(domain: "SyntheticRecording", code: 3) }
            fill(pb, frame: i, o, texture: texture)
            adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(o.fps)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? NSError(domain: "SyntheticRecording", code: 4) }
    }

    /// A light "desktop" with a dark bar that moves — enough motion that the
    /// encoder has real work, like a screen recording with a moving window.
    private static func fill(_ pb: CVPixelBuffer, frame: Int, _ o: Options, texture: Data) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let p = base.assumingMemoryBound(to: UInt8.self)
        if o.greenScreen {
            for y in 0..<o.height {
                let row = p + y * bpr
                for x in 0..<o.width {
                    row[4*x] = 0; row[4*x+1] = 255; row[4*x+2] = 0; row[4*x+3] = 255
                }
            }
            return
        }
        if o.noisy {
            let rowBytes = o.width * 4
            let shift = (frame * 12) % o.height   // 12 px per frame ≈ 360 px/s at 30 fps
            texture.withUnsafeBytes { t in
                for y in 0 ..< o.height {
                    memcpy(p + y * bpr, t.baseAddress! + (y + shift) * rowBytes, rowBytes)
                }
            }
            return
        }
        memset(p, 0xE8, bpr * o.height)
        let barW = max(8, o.width / 10)
        let x0 = (frame * 7) % max(1, o.width - barW)
        for y in stride(from: o.height / 4, to: o.height * 3 / 4, by: 1) {
            let row = p + y * bpr + x0 * 4
            memset(row, 0x30, barW * 4)
        }
    }
}

extension XCTestCase {
    /// A fresh temp directory removed after the test.
    func makeTempDir(_ label: String = #function) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MangoLoomTests-\(label.filter(\.isLetter))-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }
}
