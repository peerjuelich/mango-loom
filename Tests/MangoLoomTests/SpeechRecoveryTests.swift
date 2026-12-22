import XCTest
@testable import MangoLoom

@MainActor
final class SpeechRecoveryTests: XCTestCase {
    func testSpeechBeforeBetweenAndAfterWordsButNotSilence() {
        let gaps = Transcriber.missingSpeech(in: [
            .init(start: 2, end: 4, voice: 1),
            .init(start: 10, end: 15, voice: 0),
            .init(start: 25, end: 27, voice: 1)
        ], words: [
            .init(start: 10, duration: 0.5, text: "First", language: "en"),
            .init(start: 14, duration: 0.8, text: "Letzte", language: "de")
        ])
        XCTAssertEqual(gaps.map(\.range), [2..<4, 10.5..<14, 25..<27])
        XCTAssertEqual(gaps.map(\.language), ["en", "en", "de"])
        XCTAssertTrue(Transcriber.missingSpeech(in: [], words: []).isEmpty)
    }

    func testNoExtraWordsInPaddingOrFromOtherSpeaker() {
        let gap = Transcriber.SpeechGap(range: 20..<23, language: "en")
        let words = Transcriber.recoveredWords([
            .init(start: 0, duration: 0.7, text: "Before"),
            .init(start: 0.9, duration: 0.5, text: "Hello"),
            .init(start: 3.7, duration: 0.4, text: "world"),
            .init(start: 4.2, duration: 1, text: "After")
        ], offset: 19, gap: gap)
        XCTAssertEqual(words.map(\.text), ["Hello", "world"])
        XCTAssertEqual(words.first?.start, 20)
        XCTAssertEqual(words.last?.language, "en")
        XCTAssertEqual(words.last?.duration ?? 0, 0.3, accuracy: 0.001)
    }

    func testOneStretchedWordCannotMaskSeveralSecondsOfMissedSpeech() async throws {
        let main = Transcriber.Transcript(text: "", words: [
            .init(start: 0, duration: 1, text: "Hi.", language: "en", confidence: 0.98),
            .init(start: 5, duration: 1, text: "Bye.", language: "en", confidence: 0.99)
        ], srt: "")
        let alternate = Transcriber.Transcript(text: "", words: [
            .init(start: 1, duration: 4, text: "Ah", language: "es", confidence: 0.4)
        ], srt: "")
        let selected = try await Transcriber.multilingual([main, alternate])
        XCTAssertEqual(selected.text, "Hi. Bye.")
        let gaps = Transcriber.missingSpeech(in: [.init(start: 0, end: 6, voice: 1)], words: selected.words)
        XCTAssertEqual(gaps.map(\.range), [1..<5])
    }

    func testFailedRetryKeepsWordsAndMarksPlayableEnding() async throws {
        let words = [Transcriber.Segment(start: 1, duration: 1, text: "Hello")]
        let spans = [VoiceDetector.Span(start: 1, end: 2, voice: 1),
                     VoiceDetector.Span(start: 2.4, end: 4, voice: 2)]
        let gaps = Transcriber.missingSpeech(in: spans, words: words)
        let checked = try await Transcriber().recoverSpeech(in: makeTempDir().appendingPathComponent("gone.wav"),
            gaps: gaps, transcript: .init(text: "Hello", words: words, srt: ""), languages: [], vocabulary: [])
        let result = Transcriber.assignVoices(checked, spans: spans, source: nil)
        XCTAssertEqual(result.words.map(\.text), ["Hello", Transcriber.unclearSpeech])
        XCTAssertEqual(result.words.last?.start, 2.4)
        XCTAssertEqual(result.words.last?.speaker, "Speaker 2")
        XCTAssertTrue(result.srt.contains("00:00:02,400 --> 00:00:04,000"))
    }
}
