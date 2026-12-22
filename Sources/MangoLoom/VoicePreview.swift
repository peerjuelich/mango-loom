import AVFoundation
import SwiftUI

struct VoiceSample: Codable, Equatable {
    let role: String
    let start: Double
    let duration: Double
    let track: Int?

    init(_ segment: Transcriber.Segment) {
        role = segment.speaker ?? "Audio"
        start = segment.start
        duration = segment.duration
        track = segment.trackIndex
    }

    /// Use the longest available line, limited to six seconds in the name editor.
    static func examples(_ turns: [Transcriber.Segment]) -> [VoiceSample] {
        var samples: [VoiceSample] = []
        for turn in turns where turn.speaker != nil && turn.duration > 0 {
            let sample = VoiceSample(turn)
            if let i = samples.firstIndex(where: { $0.role == sample.role }) {
                if samples[i].duration < sample.duration { samples[i] = sample }
            } else { samples.append(sample) }
        }
        return samples
    }

    /// Build an audio-only composition bounded to the chosen line. A meeting
    /// track is isolated even when the other participant speaks over it.
    func clip(from url: URL, example: Bool) async throws -> AVMutableComposition {
        let source = AVURLAsset(url: url)
        let tracks = try await source.loadTracks(withMediaType: .audio)
        let composition = AVMutableComposition()
        let span = CMTimeRange(start: CMTime(seconds: max(0, start), preferredTimescale: 48000),
                               duration: CMTime(seconds: max(0.1, example ? min(duration, 6) : duration),
                                                preferredTimescale: 48000))
        for (index, item) in tracks.enumerated() where track == nil || track == index {
            let available = try await item.load(.timeRange)
            let range = CMTimeRangeGetIntersection(span, otherRange: available)
            guard range.isValid, !range.isEmpty, let dest = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            try dest.insertTimeRange(range, of: item, at: range.start - span.start)
        }
        guard composition.duration.seconds > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return composition
    }
}

@MainActor
final class VoicePreview: ObservableObject {
    @Published private(set) var playing: VoiceSample?
    @Published private(set) var failed = false
    private var task: Task<Void, Never>?
    private var player: AVPlayer?
    private let makePlayer: (AVPlayerItem) -> AVPlayer

    init(makePlayer: @escaping (AVPlayerItem) -> AVPlayer = { AVPlayer(playerItem: $0) }) {
        self.makePlayer = makePlayer
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.pause()
        player = nil
        playing = nil
        failed = false
    }

    func toggle(_ sample: VoiceSample, url: URL, example: Bool) {
        let pause = playing == sample
        stop()
        guard !pause else { return }
        playing = sample
        task = Task { [weak self] in
            do {
                let clip = try await sample.clip(from: url, example: example)
                try Task.checkCancellation()
                let item = AVPlayerItem(asset: clip)
                guard let audio = self?.makePlayer(item) else { return }
                self?.player = audio
                audio.play()
                defer { audio.pause() }
                let deadline = Date().addingTimeInterval(clip.duration.seconds + 10)
                while item.currentTime().seconds < clip.duration.seconds - 0.02 {
                    try await Task.sleep(for: .milliseconds(60))
                    if item.status == .failed || Date() > deadline { throw CocoaError(.fileReadCorruptFile) }
                }
                try Task.checkCancellation()
                self?.stop()
            } catch {
                guard !Task.isCancelled else { return }
                self?.stop()
                self?.failed = true
            }
        }
    }
}

struct ListenButton: View {
    @ObservedObject var preview: VoicePreview
    let sample: VoiceSample
    let url: URL
    var example = false

    var body: some View {
        let active = preview.playing == sample
        Button {
            preview.toggle(sample, url: url, example: example)
        } label: {
            Image(systemName: active ? "stop.circle.fill" : "play.circle.fill")
                .font(.title2).foregroundStyle(active ? Color.orange : Color.accentColor)
        }
        .buttonStyle(.plain)
        .help(active ? "Stop" : "Play \(sample.role) at \(TranscribeModel.stamp(sample.start, hours: sample.start >= 3600))")
        .accessibilityLabel(active ? "Stop playback" : "Play \(sample.role)")
    }
}

/// Voice activity on a shared time scale. Click a turn to audition it.
struct VoiceTimeline: View {
    let lines: [VoiceSample]
    let duration: Double
    let movie: URL
    @ObservedObject var preview: VoicePreview

    var body: some View {
        GeometryReader { proxy in
            let scale = proxy.size.width / max(0.1, duration)
            Canvas { context, size in
                let baseline = CGRect(x: 0, y: size.height / 2 - 1, width: size.width, height: 2)
                context.fill(Path(baseline), with: .color(.secondary.opacity(0.22)))
                for sample in lines {
                    let bar = CGRect(x: sample.start * scale, y: 3, width: max(2, sample.duration * scale), height: 12)
                    context.fill(Path(roundedRect: bar, cornerRadius: 3),
                                 with: .color(preview.playing == sample ? .orange : .accentColor))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { point in
                let time = point.x / max(scale, 0.0001)
                func distance(_ line: VoiceSample) -> Double {
                    max(0, line.start - time, time - line.start - line.duration)
                }
                if let nearest = lines.min(by: { distance($0) < distance($1) }) {
                    preview.toggle(nearest, url: movie, example: true)
                }
            }
        }
        .frame(height: 18)
        .help("Click a section to hear this speaker")
    }
}
