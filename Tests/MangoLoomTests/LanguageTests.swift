import AVFoundation
import Speech
import XCTest
@testable import MangoLoom

@MainActor
final class LanguageTests: XCTestCase {
    func testRegionDeduplication() {
        let local = ["es-ES", "en-US", "en-GB", "de-DE", "de-AT"].map(Locale.init(identifier:))
        let choices = Transcriber.candidates(preferred: ["de", "en-GB"].map(Locale.init(identifier:)),
                                              installed: local, supported: local)
        XCTAssertEqual(choices.map { $0.identifier(.bcp47) }, ["de-DE", "en-GB", "es-ES"])
    }

    func testContinuousSwitchWithAnUncertainWord() async throws {
        func pass(_ language: String, _ scores: [Double]) -> Transcriber.Transcript {
            let words = scores.enumerated().map { index, score in
                Transcriber.Segment(start: Double(index) / 2, duration: 0.5, text: "\(language)\(index)",
                                    language: language, confidence: score)
            }
            return .init(text: "", words: words, srt: "")
        }
        let result = try await Transcriber.multilingual([
            pass("de", [1, 0.6, 1, 0.1, 0.1, 0.1, 1, 1]),
            pass("en", [0.1, 0.8, 0.1, 1, 1, 1, 0.1, 0.1])
        ])
        XCTAssertEqual(result.text, "de0 de1 de2 en3 en4 en5 de6 de7")
        XCTAssertEqual(result.srt.components(separatedBy: "-->").count, 4)
    }

    func testRenamingSpeakersPreservesWordsTimesAndEdits() throws {
        let movie = makeTempDir().appendingPathComponent("meeting.mov")
        try Data().write(to: movie)
        let document = MeetingDocument(movie)
        defer { document.forget() }
        let model = TranscribeModel()
        XCTAssertNil(model.selectedLocale)
        model.currentURL = movie
        let result = Transcriber.meetingTranscript([
            .init(start: 0.1, duration: 1.8, text: "Call You Alex", speaker: "You", language: "en"),
            .init(start: 0.3, duration: 1.1, text: "Hallo!", speaker: "Call", language: "de")
        ])
        model.rawWords = result.words
        model.corrections = "Alex = Sam"
        let file = try TranscribeModel.saveMeetingTranscript(result, for: movie, corrections: model.corrections)
        let names = MeetingSpeakers(you: "Alex", call: "Éva")
        try model.renameSpeakers(names)
        XCTAssertEqual(model.transcript, "Alex: Call You Sam\nÉva: Hallo!")
        XCTAssertTrue(model.subtitles.contains("00:00:00,300 --> 00:00:01,400\nÉva: Hallo!"))
        XCTAssertTrue(model.subtitles.contains("Alex: Call You Sam"))
        model.includeTimestamps = true
        model.timestampsToggled()
        XCTAssertEqual(model.transcript, "[00:00] Alex: Call You Sam\n[00:00] Éva: Hallo!")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), model.transcript)
        let reopened = MeetingDocument(movie)
        XCTAssertEqual(reopened.speakers, names)
        let swapped = MeetingSpeakers(you: "Éva", call: "Alex")
        XCTAssertEqual(try reopened.rename(to: swapped), file)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "[00:00] Éva: Call You Sam\n[00:00] Alex: Hallo!")
        try "Private notes".write(to: file, atomically: true, encoding: .utf8)
        try model.renameSpeakers(.init())
        XCTAssertNotEqual(document.file, file)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Private notes")
        XCTAssertEqual(try String(contentsOf: document.file, encoding: .utf8), model.transcript)
        XCTAssertFalse(MeetingSpeakers(you: "A", call: "a").valid)
        XCTAssertFalse(MeetingSpeakers(you: "A\nB", call: "Kim").valid)
        model.selectedLocale = .current
        model.reset()
        XCTAssertNil(model.selectedLocale)
        XCTAssertEqual(model.speakers, MeetingSpeakers())
    }

    func testAutomaticSingleTrackSpanish() async throws {
        guard #available(macOS 26, *),
              await SpeechTranscriber.installedLocales.contains(where: { $0.language.languageCode?.identifier == "es" })
        else { throw XCTSkip("Needs a Spanish speech model") }
        let audio = try SyntheticRecording.makeSpeechAAC(in: makeTempDir(),
            text: "Esta mañana hemos comprado los billetes de tren para viajar a Madrid.", voice: "Mónica")
        let result = try await Transcriber().transcribe(audio, progress: { _ in })
        XCTAssertTrue(result.words.allSatisfy { $0.speaker == nil })
        XCTAssertEqual(result.words.first?.language, "es")
        XCTAssertTrue(result.text.lowercased().contains("billetes de tren"), result.text)
        XCTAssertTrue(result.srt.contains("-->"))
    }

    func testAutomaticLanguageChangesAndOverlappingSpeakers() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Needs SpeechAnalyzer") }
        let codes = await SpeechTranscriber.installedLocales.compactMap { $0.language.languageCode?.identifier }
        guard codes.contains("de"), codes.contains("en") else { throw XCTSkip("Install German and English speech models") }
        let dir = makeTempDir()
        let composition = AVMutableComposition()
        let part = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: 1))
        for (voice, text) in [
            ("Anna", "Heute besprechen wir die Planung für unsere nächste Reise nach Berlin."),
            ("Samantha", "We should book our train tickets this afternoon before the prices go up."),
            ("Anna", "Dann treffen wir uns morgen früh am Bahnhof.")
        ] {
            let clip = try SyntheticRecording.makeSpeechAAC(in: dir, text: text, voice: voice)
            let source = AVURLAsset(url: clip)
            let track = try await source.loadTracks(withMediaType: .audio)[0]
            let range = try await track.load(.timeRange)
            try part.insertTimeRange(range, of: track, at: composition.duration)
        }
        let audio = dir.appendingPathComponent("mic.m4a")
        let export = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A))
        try await export.export(to: audio, as: .m4a)
        let screen = try await SyntheticRecording.make(in: dir, .init(width: 320, height: 180, seconds: 15, fps: 10))
        let movie = dir.appendingPathComponent("meeting.mov")
        try await RecordingAssembler.merge([screen], meeting: true,
            microphones: [screen: .init(url: audio, offset: 0.2)], to: movie)
        var values: [Double] = []
        let result = try await Transcriber().transcribe(movie, progress: { values.append($0) })
        print("Synthetic meeting\n\(result.srt)")
        let remote = try XCTUnwrap(result.words.first { $0.speaker == "Call" })
        XCTAssertTrue(remote.text.lowercased().contains("fox"))
        let local = result.words.filter { $0.speaker == "You" }
        let languages = local.compactMap(\.language).reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }
        XCTAssertEqual(languages, ["de", "en", "de"])
        let text = local.map(\.text).joined(separator: " ").lowercased()
        XCTAssertTrue(text.contains("planung") && text.contains("train tickets") && text.contains("bahnhof"), text)
        XCTAssertTrue(text.contains("we should book"), text)
        XCTAssertFalse(text.contains("up. up."), text)
        XCTAssertLessThan(try XCTUnwrap(local.first).start, remote.start + remote.duration)
        XCTAssertGreaterThan(try XCTUnwrap(local.last).start, 7)
        XCTAssertEqual(values, values.sorted())
        XCTAssertEqual(values.last, 1)
    }
}
