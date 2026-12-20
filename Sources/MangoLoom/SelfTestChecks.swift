import AVFoundation
import CoreGraphics

/// Post-recording checks for `--selftest` (user-run). They verify what a person
/// would check by hand: the take has a microphone track that isn't silent, a
/// frame decodes (it plays), Save as MP4 works, and on-device transcription runs.
/// Everything here is local; no network is needed.
enum SelfTestChecks {
    static func run(on recording: URL) async -> [String] {
        var lines: [String] = []
        let asset = AVURLAsset(url: recording)

        // 1. Audio: present and not silent.
        let audio = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        if audio.isEmpty {
            lines.append("audio: FAIL — no audio track (microphone missing or denied?)")
        } else if let peak = await peakDBFS(asset: asset, track: audio[0]) {
            lines.append(peak > -50
                ? "audio: PASS — \(audio.count) track(s), peak \(Int(peak)) dBFS"
                : "audio: WARN — \(audio.count) track(s) but nearly silent (peak \(Int(peak)) dBFS). Speak during the test.")
        } else {
            lines.append("audio: WARN — couldn't read audio samples")
        }

        // 2. Playback: a frame from the middle decodes.
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        if let img = try? await gen.image(at: CMTime(seconds: duration / 2, preferredTimescale: 600)).image {
            lines.append("playback: PASS — frame at \(String(format: "%.1f", duration / 2)) s decodes (\(img.width)x\(img.height))")
        } else {
            lines.append("playback: FAIL — couldn't decode a frame")
        }

        // 3. Save as MP4 (both profiles), into a temp folder.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MangoLoomSelfTest", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for profile in [MP4ExportProfile.compatible, .web] {
            let dest = dir.appendingPathComponent("selftest-\(profile).mp4")
            try? FileManager.default.removeItem(at: dest)
            do {
                let r = try await MP4Exporter.export(recording, to: dest, profile: profile)
                lines.append("mp4 \(profile.label): PASS — \(r.width)x\(r.height) \(r.videoCodec), \(r.audioTracks) audio, "
                             + "\(String(format: "%.1f", r.duration)) s, \(r.bytes / 1000) KB → \(dest.path)")
            } catch {
                lines.append("mp4 \(profile.label): FAIL — \(error.localizedDescription)")
            }
        }

        // 4. On-device transcription of what was said.
        do {
            let locale = Locale(identifier: UserDefaults.standard.string(forKey: "transcribeLocaleID") ?? Locale.current.identifier)
            let t = try await Transcriber().transcribe(recording, locale: locale, progress: { _ in })
            lines.append("transcribe: PASS — \(t.words.count) word(s): “\(t.text.prefix(120))”")
        } catch {
            lines.append("transcribe: FAIL — \(error.localizedDescription)")
        }
        return lines
    }

    /// Loudest sample of the first audio track, in dBFS.
    private static func peakDBFS(asset: AVAsset, track: AVAssetTrack) async -> Double? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        guard reader.canAdd(out) else { return nil }
        reader.add(out)
        guard reader.startReading() else { return nil }
        var peak: Float = 0
        while let sb = out.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(sb) {
            let length = CMBlockBufferGetDataLength(block)
            var samples = [Float](repeating: 0, count: length / 4)
            // Copy (works for non-contiguous block buffers too).
            let status = samples.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            guard status == noErr else { continue }
            for v in samples { peak = max(peak, abs(v)) }
        }
        return peak > 0 ? 20 * log10(Double(peak)) : -160
    }
}
