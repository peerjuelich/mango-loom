import AVFoundation
import Foundation

/// What the MP4 is for.
enum MP4ExportProfile: Sendable {
    /// "Save as MP4": H.264 + AAC, up to 4K, plays almost anywhere
    /// (Windows, Android, browsers, Slack, YouTube). Lossless remux when the
    /// recording is already H.264 with a single audio track.
    case compatible
    /// The copy uploaded for a share link: H.264 + AAC, at most 1080p, with the
    /// index at the front so a browser can start playing before it has it all.
    case web

    var label: String { self == .compatible ? "MP4" : "web MP4" }
}

struct MP4ExportResult: Sendable {
    let url: URL
    let bytes: Int64
    let duration: Double
    let width: Int
    let height: Int
    let videoCodec: String     // FourCC, e.g. "avc1"
    let audioTracks: Int
    let remuxedWithoutReencode: Bool
}

enum MP4ExportError: LocalizedError, Equatable {
    case sourceMissing
    case noVideoTrack
    case notEnoughSpace(needed: Int64, free: Int64)
    case exportFailed(String)
    case invalidOutput(String)
    case tooLargeToShare(bytes: Int64, limit: Int64)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .sourceMissing:
            return "The recording file is missing — it may have been moved or deleted."
        case .noVideoTrack:
            return "This recording has no video. It may be empty or damaged, so there is nothing to export."
        case .notEnoughSpace(let needed, let free):
            return "Not enough disk space to export (needs about \(Self.mb(needed)), \(Self.mb(free)) free). Free up some space and try again — your recording is unchanged."
        case .exportFailed(let why):
            return "Export failed: \(why). Your original recording is unchanged."
        case .invalidOutput(let why):
            return "The exported file didn't check out (\(why)), so it was discarded. Your original recording is unchanged."
        case .tooLargeToShare(let bytes, let limit):
            return "This recording is too long to share as a link (about \(Self.mb(bytes)); the share server allows \(Self.mb(limit))). Use Save as MP4 to send the file instead, or trim it in the editor. Nothing was uploaded."
        case .cancelled:
            return "Export cancelled."
        }
    }

    private static func mb(_ b: Int64) -> String {
        b >= 1_000_000_000 ? String(format: "%.1f GB", Double(b) / 1e9) : "\(max(1, b / 1_000_000)) MB"
    }
}

/// Converts a recording (.mov, HEVC or H.264) into an MP4. The source file is
/// never modified; the output is written to a hidden temp file next to the
/// destination, verified, and only then moved into place — so a failed or
/// cancelled export never leaves a half-written MP4 behind.
enum MP4Exporter {
    /// - Parameter shareLimit: for `.web`, the server's upload cap. If the 1080p
    ///   copy comes out bigger, a 720p pass is tried before giving up with
    ///   `.tooLargeToShare`.
    static func export(_ source: URL,
                       to destination: URL,
                       profile: MP4ExportProfile,
                       shareLimit: Int64? = nil,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> MP4ExportResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path), fileSize(source) > 0 else { throw MP4ExportError.sourceMissing }

        guard source.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL else {
            throw MP4ExportError.exportFailed("choose a different destination from the original")
        }
        let asset = AVURLAsset(url: source)
        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard let video = videoTracks.first else { throw MP4ExportError.noVideoTrack }
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let duration = (try? await asset.load(.duration)) ?? .zero
        guard duration.seconds.isFinite, duration.seconds > 0 else { throw MP4ExportError.noVideoTrack }
        let codec = await fourCC(of: video)
        let natural = (try? await video.load(.naturalSize)) ?? .zero

        // Lossless remux only when it can't hurt compatibility: already H.264,
        // within H.264's practical size limit, and at most one audio track
        // (browsers and most players only ever play the first audio track).
        let canRemux = profile == .compatible
            && codec == "avc1"
            && natural.width * natural.height <= 4096 * 2304
            && audioTracks.count <= 1

        // Disk check on the destination volume. Re-encodes are normally much
        // smaller than the source; budget conservatively anyway.
        let srcBytes = fileSize(source)
        let estimate: Int64 = profile == .compatible
            ? srcBytes
            : WebTranscoder.estimatedBytes(duration: duration.seconds, displaySize: natural)
        let needed = estimate + 50_000_000
        let free = freeBytes(at: destination.deletingLastPathComponent())
        guard free > needed else { throw MP4ExportError.notEnoughSpace(needed: needed, free: free) }

        let dir = destination.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".\(destination.deletingPathExtension().lastPathComponent)-\(UUID().uuidString).partial.mp4")
        defer {
            // The temp file plus any side files AVFoundation made next to it
            // (e.g. ".sb-…" from the fast-start rewrite).
            let prefix = temp.lastPathComponent
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix(prefix) {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
        }

        do {
            if profile == .web {
                // Fixed, predictable bitrate so share uploads stay small:
                // ~3.5 Mbps at 1080p ≈ 26 MB per minute.
                let transform = (try? await video.load(.preferredTransform)) ?? .identity
                try await WebTranscoder.run(asset: asset, video: video, audio: audioTracks, duration: duration,
                                            naturalSize: natural, transform: transform, bound: .p1080, to: temp,
                                            progress: { progress($0 * 0.5) })
                if let limit = shareLimit, fileSize(temp) > limit {
                    let first = fileSize(temp)
                    Log.write("EXPORT web 1080p was \(first / 1_000_000) MB > limit \(limit / 1_000_000) MB — trying 720p")
                    try await WebTranscoder.run(asset: asset, video: video, audio: audioTracks, duration: duration,
                                                naturalSize: natural, transform: transform, bound: .p720, to: temp,
                                                progress: { progress(0.5 + $0 * 0.5) })
                    if fileSize(temp) > limit {
                        throw MP4ExportError.tooLargeToShare(bytes: fileSize(temp), limit: limit)
                    }
                }
            } else {
                try await exportWithSession(asset: asset, video: video, audio: audioTracks, duration: duration,
                                            natural: natural, remux: canRemux, to: temp, progress: progress)
            }
        } catch let e as MP4ExportError {
            throw e
        } catch {
            if Task.isCancelled || error is CancellationError { throw MP4ExportError.cancelled }
            if FriendlyError.isDiskFull(error) {
                throw MP4ExportError.notEnoughSpace(needed: needed, free: freeBytes(at: dir))
            }
            throw MP4ExportError.exportFailed((error as NSError).localizedDescription)
        }
        if Task.isCancelled { throw MP4ExportError.cancelled }

        let result = try await verify(temp, expectedDuration: duration.seconds, remuxed: canRemux)
        if Task.isCancelled { throw MP4ExportError.cancelled }
        // Both paths share a directory. An atomic rename either replaces the
        // file or leaves the original destination intact on failure.
        guard rename(temp.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        progress(1)
        Log.write("EXPORT \(profile.label) ok — \(source.lastPathComponent) → \(destination.lastPathComponent) \(result.width)x\(result.height) \(result.videoCodec) \(result.bytes / 1_000_000) MB remux=\(canRemux)")
        return MP4ExportResult(url: destination, bytes: result.bytes, duration: result.duration,
                               width: result.width, height: result.height, videoCodec: result.videoCodec,
                               audioTracks: result.audioTracks, remuxedWithoutReencode: canRemux)
    }

    /// "Save as MP4": AVAssetExportSession (passthrough remux or an H.264 preset).
    private static func exportWithSession(asset: AVURLAsset, video: AVAssetTrack, audio: [AVAssetTrack],
                                          duration: CMTime, natural: CGSize, remux: Bool, to temp: URL,
                                          progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        // Export sessions keep audio tracks separate; fold system audio + mic
        // into ONE track first so both survive in every player.
        let exportAsset: AVAsset
        var mixedAudioFile: URL?
        defer { if let mixedAudioFile { try? fm.removeItem(at: mixedAudioFile) } }
        if audio.count > 1, !remux {
            let mixed = fm.temporaryDirectory.appendingPathComponent("MangoLoom-mix-\(UUID().uuidString).m4a")
            mixedAudioFile = mixed
            exportAsset = try await mixedDown(asset: asset, video: video, audio: audio, duration: duration, scratch: mixed)
        } else {
            exportAsset = asset
        }
        let preset: String
        if remux {
            preset = AVAssetExportPresetPassthrough
        } else {
            preset = max(natural.width, natural.height) > 1920
                ? AVAssetExportPreset3840x2160      // H.264, scales down only
                : AVAssetExportPresetHighestQuality // H.264 at native size
        }
        guard let session = AVAssetExportSession(asset: exportAsset, presetName: preset) else {
            throw MP4ExportError.exportFailed("this Mac can't create an MP4 for this recording")
        }
        session.shouldOptimizeForNetworkUse = true   // "fast start": index at the front
        let watcher = Task {
            for await state in session.states(updateInterval: 0.2) {
                if case .exporting(let p) = state { progress(min(0.99, p.fractionCompleted)) }
            }
        }
        defer { watcher.cancel() }
        try await withTaskCancellationHandler {
            try await session.export(to: temp, as: .mp4)
        } onCancel: {
            session.cancelExport()
        }
    }

    /// Check an exported file before handing it to the user: an MP4 container,
    /// an H.264 video track, at most one audio track, and the right length.
    static func verify(_ url: URL, expectedDuration: Double, remuxed: Bool) async throws -> MP4ExportResult {
        guard isMP4Container(url) else { throw MP4ExportError.invalidOutput("not an MP4 file") }
        let asset = AVURLAsset(url: url)
        guard let v = try? await asset.loadTracks(withMediaType: .video).first else {
            throw MP4ExportError.invalidOutput("no video track")
        }
        let audio = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let dur = (try? await asset.load(.duration))?.seconds ?? 0
        let codec = await fourCC(of: v)
        let size = (try? await v.load(.naturalSize)) ?? .zero
        guard codec == "avc1" else { throw MP4ExportError.invalidOutput("video codec is \(codec), expected H.264") }
        guard audio.count <= 1 else { throw MP4ExportError.invalidOutput("\(audio.count) audio tracks") }
        // Allow a little slack: encoders round to frame/packet boundaries.
        guard dur.isFinite, abs(dur - expectedDuration) <= max(0.5, expectedDuration * 0.02) else {
            throw MP4ExportError.invalidOutput(String(format: "length %.1fs, expected %.1fs", dur, expectedDuration))
        }
        return MP4ExportResult(url: url, bytes: fileSize(url), duration: dur,
                               width: Int(size.width.rounded()), height: Int(size.height.rounded()),
                               videoCodec: codec, audioTracks: audio.count, remuxedWithoutReencode: remuxed)
    }

    /// True if the file starts with an ISO-BMFF `ftyp` box (MP4/MOV family).
    static func isMP4Container(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 12), head.count == 12 else { return false }
        return head[4] == 0x66 && head[5] == 0x74 && head[6] == 0x79 && head[7] == 0x70   // "ftyp"
    }

    // MARK: Helpers

    /// Export sessions keep each audio track separate, and players/browsers
    /// only play the first — so render ALL audio tracks (system audio + mic)
    /// into one mixed AAC track first, then pair it with the video.
    private static func mixedDown(asset: AVAsset, video: AVAssetTrack, audio: [AVAssetTrack],
                                  duration: CMTime, scratch: URL) async throws -> AVAsset {
        try await mixAudio(asset: asset, tracks: audio, to: scratch)
        let comp = AVMutableComposition()
        let range = CMTimeRange(start: .zero, duration: duration)
        guard let v = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let a = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw MP4ExportError.exportFailed("couldn't prepare the tracks")
        }
        try v.insertTimeRange(range, of: video, at: .zero)
        v.preferredTransform = (try? await video.load(.preferredTransform)) ?? .identity
        let mixedAsset = AVURLAsset(url: scratch)
        if let mixedTrack = try await mixedAsset.loadTracks(withMediaType: .audio).first {
            let mixedDuration = try await mixedAsset.load(.duration)
            try a.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(duration, mixedDuration)),
                                  of: mixedTrack, at: .zero)
        }
        return comp
    }

    private static func mixAudio(asset: AVAsset, tracks: [AVAssetTrack], to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        guard reader.canAdd(output) else { throw MP4ExportError.exportFailed("couldn't read the audio tracks") }
        reader.add(output)
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 160_000,
        ])
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else {
            throw MP4ExportError.exportFailed((reader.error ?? writer.error)?.localizedDescription ?? "audio mix failed")
        }
        writer.startSession(atSourceTime: .zero)
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); writer.cancelWriting(); throw MP4ExportError.cancelled }
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else {
                    throw MP4ExportError.exportFailed(writer.error?.localizedDescription ?? "audio mix stopped")
                }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            if !input.append(buffer) { break }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard reader.status == .completed, writer.status == .completed else {
            throw MP4ExportError.exportFailed((reader.error ?? writer.error)?.localizedDescription ?? "audio mix failed")
        }
    }

    static func fourCC(of track: AVAssetTrack) async -> String {
        guard let desc = try? await track.load(.formatDescriptions).first else { return "?" }
        let code = CMFormatDescriptionGetMediaSubType(desc)
        let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xFF) }
        return String(bytes: bytes, encoding: .ascii) ?? "?"
    }

    static func fileSize(_ url: URL) -> Int64 {
        Int64(((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0)
    }

    static func freeBytes(at dir: URL) -> Int64 {
        var probe = dir
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe.deleteLastPathComponent()
        }
        if let v = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let bytes = v.volumeAvailableCapacity {
            return Int64(bytes)
        }
        return .max
    }
}
