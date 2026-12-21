import AVFoundation

/// A meeting movie carries two independent, synchronized audio tracks. The
/// marker distinguishes these from arbitrary movies with alternate languages.
enum RecordingAssembler {
    static let meetingMarker = "Mango Loom Meeting v1 (Call, You)"

    static func isMeeting(_ asset: AVAsset) async throws -> Bool {
        let metadata = try await asset.load(.metadata)
        for item in metadata where item.identifier == .quickTimeMetadataDescription {
            if try await item.load(.stringValue) == meetingMarker { return true }
        }
        return false
    }

    struct Microphone {
        let url: URL
        /// Positive when the first mic sample arrived after the first screen frame.
        let offset: Double
    }

    static func merge(_ clips: [URL], meeting: Bool, microphones: [URL: Microphone],
                      to output: URL) async throws {
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: 1) else {
            throw RecordingError.exportFailed
        }
        var sound = RecordingAudio()
        let call = meeting ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: 2) : nil
        let voice = meeting ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: 3) : nil
        var cursor = CMTime.zero
        var sizes: [CGSize] = []
        var ranges: [CMTimeRange] = []
        for url in clips {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            guard duration.isNumeric, duration > .zero, let source = try await asset.loadTracks(withMediaType: .video).first else {
                throw RecordingError.exportFailed
            }
            let span = CMTimeRange(start: .zero, duration: duration)
            try video.insertTimeRange(span, of: source, at: cursor)
            sizes.append(try await source.load(.naturalSize))
            ranges.append(CMTimeRange(start: cursor, duration: duration))
            if meeting {
                guard let call, let voice, let incoming = try await asset.loadTracks(withMediaType: .audio).first,
                      let mic = microphones[url] else { throw RecordingError.missingMeetingAudio }
                let micAsset = AVURLAsset(url: mic.url)
                guard let local = try await micAsset.loadTracks(withMediaType: .audio).first else {
                    throw RecordingError.missingMeetingAudio
                }
                try await insert(incoming, into: call, cursor: cursor, span: span, offset: .zero)
                let offset = CMTime(seconds: mic.offset, preferredTimescale: 48000)
                try await insert(local, into: voice, cursor: cursor, span: span, offset: offset)
            } else {
                try await sound.append(asset, range: span, to: composition, at: cursor)
            }
            cursor = cursor + duration
        }
        guard let first = sizes.first else { throw RecordingError.exportFailed }
        let resize = sizes.contains { $0 != first }
        let preset = resize ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetPassthrough
        let scratch = output.deletingLastPathComponent().appendingPathComponent(".render-\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: scratch) }
        func export(_ preset: String) async throws {
            guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
                throw RecordingError.exportFailed
            }
            if meeting {
                let tag = AVMutableMetadataItem()
                tag.identifier = .quickTimeMetadataDescription
                tag.value = meetingMarker as NSString
                session.metadata = [tag]
            }
            if resize {
                // Preserve the largest capture's resolution. Letterbox other aspect
                // ratios instead of stretching them or exposing unselected pixels.
                let canvas = sizes.max { $0.width * $0.height < $1.width * $1.height } ?? first
                let pipeline = AVMutableVideoComposition()
                pipeline.renderSize = canvas
                pipeline.frameDuration = CMTime(value: 1, timescale: 60)
                pipeline.instructions = zip(ranges, sizes).map { range, size in
                    let scale = min(canvas.width / size.width, canvas.height / size.height)
                    let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                        tx: (canvas.width - size.width * scale) / 2, ty: (canvas.height - size.height * scale) / 2)
                    let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
                    layer.setTransform(transform, at: range.start)
                    let step = AVMutableVideoCompositionInstruction()
                    step.timeRange = range
                    step.layerInstructions = [layer]
                    return step
                }
                session.videoComposition = pipeline
            }
            try await session.export(to: scratch, as: .mov)
        }
        do { try await export(preset) }
        catch where !resize {
            try? FileManager.default.removeItem(at: scratch)
            try await export(AVAssetExportPresetHEVCHighestQuality)
        }
        if meeting {
            let saved = AVURLAsset(url: scratch)
            guard try await saved.loadTracks(withMediaType: .audio).count == 2,
                  try await isMeeting(saved) else { throw RecordingError.missingMeetingAudio }
        }
        try FileManager.default.moveItem(at: scratch, to: output)
    }

    private static func insert(_ track: AVAssetTrack, into target: AVMutableCompositionTrack,
                               cursor: CMTime, span: CMTimeRange, offset: CMTime) async throws {
        let range = try await track.load(.timeRange)
        let available = CMTimeRange(start: range.start + offset, duration: range.duration)
        let overlap = CMTimeRangeGetIntersection(span, otherRange: available)
        guard overlap.isValid, !overlap.isEmpty else { throw RecordingError.missingMeetingAudio }
        try target.insertTimeRange(CMTimeRange(start: overlap.start - offset, duration: overlap.duration),
                                   of: track, at: cursor + overlap.start)
    }
}
