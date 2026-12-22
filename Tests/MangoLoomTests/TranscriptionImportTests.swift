import AVFoundation
import XCTest
@testable import MangoLoom

@MainActor
final class TranscriptionImportTests: XCTestCase {
    func testExpiredDropStillPlaysAndResetRemovesCopy() async throws {
        let folder = makeTempDir().appendingPathComponent(".com.apple.uikit.itemprovider.temporary.test")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let memo = folder.appendingPathComponent("Memo .m4a")
        try fm.moveItem(at: SyntheticRecording.makeSpeechAAC(in: folder), to: memo)
        let original = try Data(contentsOf: memo)
        let handle = try XCTUnwrap(TranscriptionImport.openIfTemporary(memo))
        try fm.removeItem(at: folder)
        let model = TranscribeModel()
        model.retainedImport = try await TranscriptionImport.prepare(handle, original: memo)
        let staged = try XCTUnwrap(model.retainedImport?.url)
        model.currentURL = staged
        XCTAssertEqual(try Data(contentsOf: staged), original)
        XCTAssertEqual(try fm.attributesOfItem(atPath: staged.path)[.posixPermissions] as? Int, 0o600)
        let sample = VoiceSample(.init(start: 0.2, duration: 1.2, text: "", speaker: "Speaker 1"))
        let clip = try await sample.clip(from: staged, example: true)
        let duration = try await clip.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 1)
        model.reset()
        XCTAssertFalse(fm.fileExists(atPath: staged.deletingLastPathComponent().path))
    }

    func testRepeatDropRestoresNamesAndProtectsEditedCopies() async throws {
        let downloads = makeTempDir()
        func drop() async throws -> TranscriptionImport {
            let source = makeTempDir().appendingPathComponent("Memo .m4a")
            try Data("example".utf8).write(to: source)
            let handle = try XCTUnwrap(TranscriptionImport.openIfTemporary(source))
            return try await TranscriptionImport.prepare(handle, original: source)
        }
        let first = try await drop()
        let doc = MeetingDocument(first.url, importID: first.contentID, downloads: downloads)
        defer { doc.forget() }
        XCTAssertEqual(doc.file.lastPathComponent, "Memo.transcript.txt")
        let existing = downloads.appendingPathComponent("Memo.transcript.txt")
        try Data("another file".utf8).write(to: existing)
        let transcript = Transcriber.meetingTranscript([
            .init(start: 0, duration: 2, text: "Hello", speaker: "Speaker 1"),
            .init(start: 3, duration: 1, text: "Again", speaker: "Speaker 2")
        ])
        var names = MeetingSpeakers(other: ["Speaker 1": "Sam", "Speaker 2": "Sam"])
        let saved = try TranscribeModel.saveMeetingTranscript(transcript, for: first.url,
            corrections: "", names: names, document: doc)
        XCTAssertEqual(saved.deletingLastPathComponent().path, downloads.path)
        XCTAssertNotEqual(saved, existing)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "another file")
        let again = try await drop()
        XCTAssertNotEqual(again.url, first.url)
        let reopened = MeetingDocument(again.url, importID: again.contentID, downloads: downloads)
        XCTAssertEqual(reopened.file, saved)
        XCTAssertEqual(reopened.speakers, names)
        names.set("Speaker 2", to: "Alex")
        XCTAssertEqual(try reopened.rename(to: names), saved)
        let renamed = try String(contentsOf: saved, encoding: .utf8)
        XCTAssertTrue(renamed.contains("Alex: Again"))
        try Data("manual edit".utf8).write(to: saved)
        let copy = try TranscribeModel.saveMeetingTranscript(transcript, for: again.url,
            corrections: "", names: names, document: reopened)
        XCTAssertNotEqual(copy, saved)
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "manual edit")
    }

    func testMissingSourceDirectoryFallsBackToDownloads() throws {
        let downloads = makeTempDir()
        let source = makeTempDir().appendingPathComponent("gone/Call.mov")
        let doc = MeetingDocument(source, downloads: downloads)
        defer { doc.forget() }
        let file = try doc.write("Test", speakers: MeetingSpeakers(), update: true, samples: [], lineRoles: [])
        XCTAssertEqual(file.path, downloads.appendingPathComponent("Call.transcript.txt").path)
        XCTAssertEqual(doc.file, file)
        XCTAssertEqual(try doc.write("New", speakers: MeetingSpeakers(), update: true, samples: [], lineRoles: []), file)
    }
}
