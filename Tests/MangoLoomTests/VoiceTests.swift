import AVFoundation
import XCTest
@testable import MangoLoom

@MainActor
final class VoiceTests: XCTestCase {
    func testSameVoiceReturnsAndCanBeNamedOnce() throws {
        let raw = Transcriber.Transcript(text: "", words: [
            .init(start: 1, duration: 1, text: "Hello"),
            .init(start: 3, duration: 1, text: "How are you?"),
            .init(start: 5, duration: 2, text: "Great, Timon.")
        ], srt: "")
        let turns = Transcriber.assignVoices(raw, spans: [
            .init(start: 0, end: 2, voice: 4), .init(start: 2, end: 4, voice: 1),
            .init(start: 4, end: 8, voice: 4)
        ], source: nil)
        XCTAssertEqual(turns.words.compactMap(\.speaker), ["Speaker 1", "Speaker 2", "Speaker 1"])
        XCTAssertEqual(VoiceSample.examples(turns.words).map(\.start), [5, 3])
        let file = makeTempDir().appendingPathComponent("phone.wav")
        try Data().write(to: file)
        let doc = MeetingDocument(file)
        defer { doc.forget() }
        let model = TranscribeModel()
        model.currentURL = file
        model.rawWords = turns.words
        var names = MeetingSpeakers()
        names.set("Speaker 1", to: "Me")
        names.set("Speaker 2", to: "Timon")
        try model.renameSpeakers(names)
        XCTAssertEqual(model.transcript, "Me: Hello\nTimon: How are you?\nMe: Great, Timon.")
        XCTAssertTrue(model.subtitles.contains("Timon: How are you?"))
        XCTAssertEqual(MeetingDocument(file).samples, VoiceSample.examples(turns.words))
        XCTAssertEqual(doc.speakers, names)
        names.set("Speaker 2", to: "Sam")
        let text = try String(contentsOf: doc.rename(to: names), encoding: .utf8)
        XCTAssertTrue(text.contains("Sam: How are you?") && text.contains("Me: Great, Timon."))
    }

    func testMeetingPreviewSelectsOnlyTheRequestedTrack() async throws {
        let dir = makeTempDir()
        let screen = try await SyntheticRecording.make(in: dir, .init(width: 320, height: 180, seconds: 4))
        let mic = try SyntheticRecording.makeSpeechAAC(in: dir, text: "Welcome to London this morning.")
        let movie = dir.appendingPathComponent("meeting.mov")
        try await RecordingAssembler.merge([screen], meeting: true,
            microphones: [screen: .init(url: mic, offset: 0.1)], to: movie)
        let original = AVURLAsset(url: movie)
        let audio = try await original.loadTracks(withMediaType: .audio)
        for index in [0, 1] {
            let sample = VoiceSample(.init(start: 0.4, duration: 1.3, text: "", trackIndex: index))
            let clip = try await sample.clip(from: movie, example: false)
            let tracks = try await clip.loadTracks(withMediaType: .audio)
            XCTAssertEqual(tracks.count, 1)
            let duration = try await clip.load(.duration)
            XCTAssertEqual(duration.seconds, 1.3, accuracy: 0.01)
            let track = try XCTUnwrap(tracks.first as? AVCompositionTrack)
            let segments = try await track.load(.segments)
            XCTAssertEqual((segments.last as? AVCompositionTrackSegment)?.sourceTrackID, audio[index].trackID)
            XCTAssertEqual(try XCTUnwrap(segments.last).timeMapping.source.start.seconds, 0.4, accuracy: 0.01)
        }
    }

    func testPlayAndStopWithoutSoundOutput() async throws {
        let file = try SyntheticRecording.makeSpeechAAC(in: makeTempDir())
        var player: AVPlayer?
        let controller = VoicePreview { item in
            let muted = AVPlayer(playerItem: item)
            muted.isMuted = true
            player = muted
            return muted
        }
        let sample = VoiceSample(.init(start: 0.2, duration: 0.8, text: ""))
        controller.toggle(sample, url: file, example: true)
        XCTAssertEqual(controller.playing, sample)
        for _ in 0..<200 where controller.playing != nil {
            try await Task.sleep(for: .milliseconds(60))
        }
        XCTAssertFalse(controller.failed)
        XCTAssertNil(controller.playing)
        XCTAssertGreaterThan(try XCTUnwrap(player).currentTime().seconds, 0.7)
        controller.toggle(sample, url: file, example: true)
        controller.toggle(sample, url: file, example: true)
        XCTAssertNil(controller.playing)
    }

    func testSingleMicDiarizationAndTimedPreviews() async throws {
        guard let path = ProcessInfo.processInfo.environment["MANGO_TEST_SPEAKER_MODELS"] else {
            throw XCTSkip("Set MANGO_TEST_SPEAKER_MODELS to the prepared folder")
        }
        let dir = makeTempDir()
        let audio = dir.appendingPathComponent("phone.m4a")
        let mix = AVMutableComposition()
        let track = try XCTUnwrap(mix.addMutableTrack(withMediaType: .audio, preferredTrackID: 1))
        for (voice, text) in [
            ("Samantha", "Good morning. How are you doing today? I hope you enjoyed the weekend."),
            ("Daniel", "Thank you very much. I had a lovely time with my family in London."),
            ("Samantha", "That sounds wonderful. Shall we talk about our plans for the summer?"),
            ("Daniel", "Yes. I would like to book the train tickets before next Friday.")
        ] {
            let clip = try SyntheticRecording.makeSpeechAAC(in: dir, text: text, voice: voice)
            let source = AVURLAsset(url: clip)
            let part = try await source.loadTracks(withMediaType: .audio)[0]
            let range = try await part.load(.timeRange)
            try track.insertTimeRange(range, of: part, at: mix.duration)
        }
        let session = try XCTUnwrap(AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetAppleM4A))
        try await session.export(to: audio, as: .m4a)
        let engine = Transcriber(speakerModels: URL(fileURLWithPath: path))
        let transcript = try await engine.transcribe(audio, progress: { _ in })
        print("Synthetic phone\n\(transcript.srt)")
        XCTAssertFalse(transcript.text.lowercased().contains("summer?\nspeaker 1: summer?"))
        let roles = transcript.words.compactMap(\.speaker).reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }
        XCTAssertEqual(roles, ["Speaker 1", "Speaker 2", "Speaker 1", "Speaker 2"])
        let samples = VoiceSample.examples(transcript.words)
        XCTAssertEqual(samples.count, 2)
        for sample in samples {
            let clip = try await sample.clip(from: audio, example: true)
            let duration = try await clip.load(.duration)
            XCTAssertGreaterThan(duration.seconds, 1)
            XCTAssertLessThanOrEqual(duration.seconds, 6.01)
        }
    }
}
