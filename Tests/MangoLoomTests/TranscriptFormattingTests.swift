import XCTest
@testable import MangoLoom

/// Pure-logic checks for the existing transcript formatting (timestamps,
/// auto-corrections, vocabulary parsing) so refactors can't silently change
/// what "Copy text" / "Download .txt" produce.
@MainActor
final class TranscriptFormattingTests: XCTestCase {
    private func word(_ start: Double, _ text: String) -> Transcriber.Segment {
        Transcriber.Segment(start: start, duration: 0.3, text: text)
    }

    func testSecondLinesGroupsWordsBySecondAndSkipsSilence() {
        let words = [word(0.1, "Hello"), word(0.7, "there."), word(3.2, "Next"), word(3.9, "line")]
        let lines = TranscribeModel.secondLines(from: words)
        XCTAssertEqual(lines.map(\.start), [0, 3])
        XCTAssertEqual(lines.map(\.text), ["Hello there.", "Next line"])
    }

    func testStampFormatsMinutesAndHours() {
        XCTAssertEqual(TranscribeModel.stamp(7, hours: false), "00:07")
        XCTAssertEqual(TranscribeModel.stamp(83, hours: false), "01:23")
        XCTAssertEqual(TranscribeModel.stamp(3723, hours: true), "1:02:03")
    }

    func testCorrectionsAreWholeWordAndCaseInsensitive() {
        let rules = "NADN = n8n\nfoo -> bar"
        XCTAssertEqual(TranscribeModel.corrected("I use nadn and NADNX, foo!", with: rules),
                       "I use n8n and NADNX, bar!")
    }

    func testTimestampedTranscriptMatchesCopiedText() {
        let m = TranscribeModel()
        m.rawTranscript = "Hello there. Next line"
        m.rawWords = [word(0.1, "Hello"), word(0.7, "there."), word(3.2, "Next"), word(3.9, "line")]
        m.includeTimestamps = true
        m.rebuildTranscript()
        XCTAssertEqual(m.transcript, "[00:00] Hello there.\n[00:03] Next line")
        m.includeTimestamps = false
        m.rebuildTranscript()
        XCTAssertEqual(m.transcript, "Hello there. Next line")
    }

    func testVocabularyParsing() {
        XCTAssertEqual(TranscribeModel.parsedVocabulary("Acme, Widgetron\n  Foo Bar ,"),
                       ["Acme", "Widgetron", "Foo Bar"])
    }
}
