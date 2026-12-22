import XCTest
@testable import MangoLoom

@MainActor
final class VoiceProfileTests: XCTestCase {
    private let first = VoicePrint(vector: [1, 0, 0], seconds: 4)
    private let second = VoicePrint(vector: [0, 1, 0], seconds: 5)

    func testBatchKeepsCompatibleSamplesAndReportsEachRejectedRole() throws {
        let store = VoiceProfileStore(keychain: nil)
        try store.update { try $0.remember(first, as: "Alex") }
        let similar = VoicePrint(vector: [0.8, 0, 0.6], seconds: 3)
        let requests: [VoiceProfiles.Request] = [
            .init(role: "Speaker 1", name: "Alex", voice: second),
            .init(role: "Speaker 3", name: "Sam", voice: second),
            .init(role: "Speaker 4", name: "alex", voice: similar),
            .init(role: "Speaker 5", name: "Pat", voice: nil)
        ]
        var results: [String: VoiceProfiles.Outcome] = [:]
        try store.update { results = $0.enroll(requests) }
        XCTAssertEqual(results, ["Speaker 1": .mismatch, "Speaker 3": .added,
                                 "Speaker 4": .added, "Speaker 5": .unclear])
        XCTAssertEqual(store.profiles.sampleCount(for: "Alex"), 2)
        XCTAssertEqual(store.profiles.match(second), "Sam")
        XCTAssertEqual(store.profiles.match(first), "Alex")
        XCTAssertEqual(store.profiles.names, ["Alex", "Sam"])
        let saved = store.profiles
        try store.update { results = $0.enroll(requests) }
        XCTAssertEqual(results["Speaker 3"], .duplicate)
        XCTAssertEqual(results["Speaker 4"], .duplicate)
        XCTAssertEqual(store.profiles, saved)
    }

    func testBatchCannotUseAnotherNewSampleToPassTheVoiceCheck() throws {
        var profiles = VoiceProfiles()
        try profiles.remember(first, as: "Sam")
        let bridge = VoicePrint(vector: [0.8, 0.6, 0], seconds: 4)
        let unrelated = VoicePrint(vector: [0.28, 0.96, 0], seconds: 4)
        let results = profiles.enroll([
            .init(role: "A", name: "Sam", voice: bridge),
            .init(role: "B", name: "Sam", voice: unrelated)
        ])
        XCTAssertEqual(results, ["A": .added, "B": .mismatch])
        XCTAssertEqual(profiles.sampleCount(for: "Sam"), 2)
    }

    func testBatchWithConflictingNewNameDoesNotGuessBasedOnRowOrder() {
        let requests: [VoiceProfiles.Request] = [
            .init(role: "One", name: "Alex", voice: first),
            .init(role: "Two", name: " alex ", voice: second)
        ]
        for order in [requests, Array(requests.reversed())] {
            var profiles = VoiceProfiles()
            XCTAssertEqual(profiles.enroll(order), ["One": .split, "Two": .split])
            XCTAssertTrue(profiles.names.isEmpty)
            XCTAssertEqual(profiles.enroll([requests[0]])["One"], .added)
            XCTAssertEqual(profiles.match(first), "Alex")
        }
    }

    func testPreviewProfilesStayInMemory() throws {
        let store = VoiceProfileStore(keychain: nil)
        try store.update { try $0.remember(first, as: "Example") }
        store.reload()
        XCTAssertEqual(store.profiles.names, ["Example"])
        XCTAssertTrue(VoiceProfileStore(keychain: nil).profiles.names.isEmpty)
    }

    func testRejectsUnclearAndAmbiguousVoices() throws {
        var profiles = VoiceProfiles()
        try profiles.remember(first, as: "Alex")
        try profiles.remember(second, as: "Sam")
        XCTAssertEqual(profiles.match(first), "Alex")
        XCTAssertNil(profiles.match(.init(vector: [0, 0, 1], seconds: 8)))
        XCTAssertNil(profiles.match(.init(vector: [0.7071, 0.7071, 0], seconds: 6)))
        XCTAssertNil(profiles.match(.init(vector: first.vector, seconds: 0.5)))
        XCTAssertNil(profiles.match(.init(vector: [.nan, 0, 1], seconds: 6)))
        XCTAssertThrowsError(try profiles.remember(second, as: "alex"))
        XCTAssertThrowsError(try profiles.remember(.init(vector: [], seconds: 3), as: "Empty"))
        XCTAssertEqual(profiles.names, ["Alex", "Sam"])
        profiles.forget("Alex")
        XCTAssertNil(profiles.match(first))
    }

    func testMultipleReferencesRequireAgreementAndRejectSimilarRivals() throws {
        var profiles = VoiceProfiles()
        try profiles.remember(first, as: "Alex")
        try profiles.remember(first, as: "Alex")
        XCTAssertEqual(profiles.sampleCount(for: "Alex"), 1)
        let extra = VoicePrint(vector: [0.8, 0.6, 0], seconds: 4)
        try profiles.remember(extra, as: "Alex")
        XCTAssertEqual(profiles.sampleCount(for: "Alex"), 2)
        XCTAssertEqual(profiles.match(first), "Alex")
        // Very close to the first sample, but unlike the other one.
        XCTAssertNil(profiles.match(.init(vector: [0.96, -0.28, 0], seconds: 5)))
        let rival = VoicePrint(vector: [0.96, 0.28, 0], seconds: 4)
        try profiles.remember(rival, as: "Sam")
        XCTAssertNil(profiles.match(first))
        XCTAssertNil(profiles.match(rival))
    }

    func testNamesFollowVoicesAndRespectOverrides() throws {
        let id = "test-voice-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        let dir = makeTempDir()
        let document = MeetingDocument(dir.appendingPathComponent("call.mov"), defaults: defaults)
        var profiles = VoiceProfiles()
        try profiles.remember(first, as: "Alex")
        try profiles.remember(second, as: "Sam")
        let voices = ["Call": first, "You": second]
        XCTAssertEqual(document.resolvedNames(for: voices, profiles: profiles), .init(you: "Sam", call: "Alex"))
        defaults.set(false, forKey: "matchVoiceProfiles")
        XCTAssertEqual(document.resolvedNames(for: voices, profiles: profiles), .init())
        defaults.set(true, forKey: "matchVoiceProfiles")
        let manual = MeetingSpeakers(you: "My mic", call: "Guest")
        _ = try document.write("[00:00] Guest: Hi", speakers: manual, update: false, samples: [], lineRoles: ["Call"])
        XCTAssertEqual(document.resolvedNames(for: voices, profiles: profiles), manual)
    }

    func testDuplicateNamesCanBeSeparatedAfterReopening() throws {
        let movie = makeTempDir().appendingPathComponent("call.mov")
        let doc = MeetingDocument(movie)
        defer { doc.forget() }
        let result = Transcriber.meetingTranscript((1...4).map { i in
            .init(start: Double(i), duration: 1, text: "Line \(i)", speaker: "Speaker \(i)")
        })
        var names = MeetingSpeakers(other: ["Speaker 1": "Sam", "Speaker 2": "Alex",
                                             "Speaker 3": "Alex", "Speaker 4": "Sam"])
        XCTAssertTrue(names.valid)
        let file = try TranscribeModel.saveMeetingTranscript(result, for: movie, corrections: "", names: names)
        names.set("Speaker 3", to: "Pat")
        _ = try MeetingDocument(movie).rename(to: names)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(text, "[00:01] Sam: Line 1\n[00:02] Alex: Line 2\n[00:03] Pat: Line 3\n[00:04] Sam: Line 4")
        try (text + "\n[00:05] Sam: Another edit").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try doc.rename(to: .init()))
    }

    func testKeychainRoundTripWithIsolatedSyntheticProfiles() throws {
        guard ProcessInfo.processInfo.environment["MANGO_TEST_LOCAL_KEYCHAIN"] == "1" else {
            throw XCTSkip("Optional local Keychain test")
        }
        let storage = VoiceKeychain(service: "com.mangoloom.profile-test-\(UUID())")
        defer { try? storage.save(VoiceProfiles()) }
        let store = VoiceProfileStore(keychain: storage)
        let sample = VoicePrint(vector: [1] + Array(repeating: Float.zero, count: 511), seconds: 3)
        try store.update { try $0.remember(sample, as: "Synthetic") }
        let reopened = VoiceProfileStore(keychain: storage)
        XCTAssertEqual(reopened.profiles.match(sample), "Synthetic")
        try reopened.update { try $0.remember(second, as: "Another") }
        XCTAssertEqual(try storage.load().names, ["Another", "Synthetic"])
        try reopened.update { $0.forget("Synthetic"); $0.forget("Another") }
        XCTAssertTrue(try storage.load().names.isEmpty)
    }

    func testRealVoicesMatchAcrossDifferentSpeechAndReversedOrder() async throws {
        guard let path = ProcessInfo.processInfo.environment["MANGO_TEST_SPEAKER_MODELS"] else {
            throw XCTSkip("Set MANGO_TEST_SPEAKER_MODELS to the prepared folder")
        }
        let engine = Transcriber(speakerModels: URL(fileURLWithPath: path))
        let dir = makeTempDir()
        func speech(_ voice: String, _ words: String) async throws -> Transcriber.Transcript {
            let url = try SyntheticRecording.makeSpeechAAC(in: dir, text: words, voice: voice)
            return try await engine.transcribe(url, locale: .init(identifier: "en-US"), progress: { _ in })
        }
        let a = try await speech("Samantha", "Good morning. How are you doing today? I hope you enjoyed the weekend.")
        let b = try await speech("Daniel", "Thank you very much. I had a lovely time with my family in London.")
        var profiles = VoiceProfiles()
        try profiles.remember(try XCTUnwrap(a.voices["Speaker 1"]), as: "First")
        try profiles.remember(try XCTUnwrap(b.voices["Speaker 1"]), as: "Second")
        let c = try await speech("Daniel", "Yes. I would like to book the train tickets before next Friday.")
        let d = try await speech("Samantha", "That sounds wonderful. Shall we talk about our plans for the summer?")
        let incoming = try XCTUnwrap(c.voices["Speaker 1"])
        let local = try XCTUnwrap(d.voices["Speaker 1"])
        let document = MeetingDocument(dir.appendingPathComponent("different.mov"))
        XCTAssertEqual(document.resolvedNames(for: ["Call": incoming, "You": local], profiles: profiles),
                       .init(you: "First", call: "Second"))
        let original = try SyntheticRecording.makeSpeechAAC(in: dir,
            text: "Good morning. How are you doing today? I hope you enjoyed the weekend.", voice: "Samantha")
        let clip = VoiceSample(.init(start: 0, duration: 4.1, text: "", speaker: "You"))
        let fromLibrary = try await engine.voiceForEnrollment(clip, movie: original)
        XCTAssertEqual(profiles.match(fromLibrary), "First")
    }
}
