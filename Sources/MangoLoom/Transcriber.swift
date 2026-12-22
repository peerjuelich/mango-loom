import Foundation
import AVFoundation
import Speech

/// On-device speech-to-text for finished recordings — no cost, and once the
/// language model is on the Mac, **no internet either**.
///
/// On macOS 26+ this uses the modern `SpeechAnalyzer`/`SpeechTranscriber` stack,
/// which runs fully offline. The one and only time it needs the network is to
/// download the language model the first time (then it's cached forever and
/// every later transcription works on a plane / with Wi-Fi off). On older macOS
/// it falls back to `SFSpeechRecognizer`, forced to on-device so we never
/// silently stream audio to Apple's servers.
///
/// Produces a plain transcript, word-level timings, and a timed `.srt`,
/// returned in-memory.
@MainActor
final class Transcriber {
    private let speakerModels: URL?

    init(speakerModels: URL? = VoiceDetector.bundled) {
        self.speakerModels = speakerModels
    }

    struct Segment {
        let start: Double
        let duration: Double
        let text: String
        var speaker: String? = nil
        var language: String? = nil
        var confidence: Double = 0.5
        var trackIndex: Int? = nil
    }
    /// The finished transcription, returned in-memory — nothing is written to
    /// disk unless the caller chooses to save it. `words` are timed against the
    /// source, for timestamped output.
    struct Transcript {
        let text: String
        let words: [Segment]
        let srt: String
        var voices: [String: VoicePrint] = [:]
    }

    enum TranscribeError: LocalizedError {
        case notAuthorized, recognizerUnavailable, modelNotInstalled(String)
        case noAudioTrack, cancelled, failed(String)
        var isCancelled: Bool { if case .cancelled = self { return true }; return false }
        var errorDescription: String? {
            switch self {
            case .notAuthorized:
                return "Speech recognition isn't allowed. Enable it for Mango Loom in System Settings → Privacy & Security → Speech Recognition, then try again."
            case .recognizerUnavailable:
                return "On-device speech recognition isn't available for your language yet."
            case .modelNotInstalled(let lang):
                return "The \(lang) speech model isn't on this Mac yet. Connect to the internet once so Mango Loom can download it — after that, transcription runs fully offline (no Wi-Fi needed)."
            case .noAudioTrack:
                return "This recording has no audio to transcribe."
            case .cancelled:
                return "Transcription cancelled."
            case .failed(let m):
                return m
            }
        }
    }

    /// Legacy path only: stay safely under SFSpeechRecognizer's per-request length limit.
    private static let chunkSeconds: Double = 50

    /// Extracting + resampling the audio needs temp-file room roughly on the
    /// order of the source file; refuse up front with a clear reason rather
    /// than fail deep inside afconvert/AVAssetExportSession with a raw code.
    private static let minFreeBytesToTranscribe: Int64 = 1 * 1024 * 1024 * 1024   // 1 GB

    /// A nil locale detects changes throughout the file, independently per track.
    /// `vocabulary` is a list of proper nouns / jargon the recognizer should be
    /// biased toward — names it has no other way to know (a person, a brand, an
    /// org) otherwise get guessed phonetically and come out differently every time.
    /// `progress` is a 0…1 fraction; `status` reports one-off states like a download.
    func transcribe(_ mediaURL: URL,
                    locale: Locale? = nil,
                    vocabulary: [String] = [],
                    progress: @escaping (Double) -> Void,
                    status: @escaping (String) -> Void = { _ in }) async throws -> Transcript {
        let free = Self.freeDiskBytes()
        if free < Self.minFreeBytesToTranscribe {
            Log.write("TRANSCRIBE blocked — only \(free) bytes free")
            throw TranscribeError.failed(
                "Your disk is full (\(String(format: "%.1f", Double(free) / 1_000_000_000)) GB free) — "
                + "free up some space, then try again.")
        }
        let asset = AVURLAsset(url: mediaURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        if tracks.count > 1 {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MangoAudio-\(UUID())")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            if tracks.count == 2, try await RecordingAssembler.isMeeting(asset) {
                var lines: [Segment] = []
                var voices: [String: VoicePrint] = [:]
                for (index, track) in tracks.enumerated() {
                    try Task.checkCancellation()
                    let speaker = index == 0 ? "Call" : "You"
                    status("Transcribing \(speaker)…")
                    let input = AVMutableComposition()
                    let range = try await track.load(.timeRange)
                    guard let part = input.addMutableTrack(withMediaType: .audio, preferredTrackID: 1) else {
                        throw TranscribeError.noAudioTrack
                    }
                    try part.insertTimeRange(range, of: track, at: .zero)
                    let url = folder.appendingPathComponent("\(index).m4a")
                    try await Self.exportAudio(from: input, range: CMTimeRange(start: .zero, duration: range.duration), to: url)
                    let result = try await recognizeFile(url, locale: locale, vocabulary: vocabulary, source: speaker,
                        progress: { progress((Double(index) + $0) / 2) },
                        status: { status($0.isEmpty ? "Transcribing \(speaker)…" : $0) })
                    voices.merge(result.voices) { _, new in new }
                    let start = range.start.seconds
                    let turns = result.words.first?.speaker != nil ? result.words : Self.turns(result.words)
                    if turns.isEmpty && !result.text.isEmpty {
                        lines.append(Segment(start: start, duration: range.duration.seconds,
                                             text: result.text, speaker: speaker, trackIndex: index))
                    }
                    for turn in turns {
                        lines.append(Segment(start: start + turn.start, duration: turn.duration,
                                             text: turn.text, speaker: turn.speaker ?? speaker,
                                             language: turn.language, trackIndex: index))
                    }
                }
                var meeting = Self.meetingTranscript(lines)
                meeting.voices = voices
                return meeting
            }
            // Other multi-track recordings can contain system and microphone
            // sound in unknown order. Include both without guessing speakers.
            let mix = folder.appendingPathComponent("mix.m4a")
            try await MP4Exporter.mixAudio(asset: asset, tracks: tracks, to: mix)
            return try await recognizeFile(mix, locale: locale, vocabulary: vocabulary, progress: progress, status: status)
        }
        return try await recognizeFile(mediaURL, locale: locale, vocabulary: vocabulary, progress: progress, status: status)
    }

    static func meetingTranscript(_ segments: [Segment]) -> Transcript {
        let lines = segments.sorted { $0.start < $1.start }
        let cues = lines.map { segment in
            (start: segment.start, end: segment.start + segment.duration,
             text: (segment.speaker.map { $0 + ": " } ?? "") + segment.text, language: segment.language)
        }
        return Transcript(text: cues.map(\.text).joined(separator: "\n"), words: lines, srt: srt(cues: cues))
    }

    /// Keep each change of voice as a hard caption boundary, even mid-sentence.
    static func turns(_ words: [Segment]) -> [Segment] {
        var result: [Segment] = []
        var start = 0
        while start < words.count {
            var end = start + 1
            let speaker = words[start].speaker
            while end < words.count && words[end].speaker == speaker { end += 1 }
            for cue in wordCues(Array(words[start..<end])) {
                result.append(Segment(start: cue.start, duration: cue.end - cue.start,
                                      text: cue.text, speaker: speaker, language: cue.language))
            }
            start = end
        }
        return result
    }

    static func assignVoices(_ transcript: Transcript, spans: [VoiceDetector.Span], source: String?,
                             voices: [Int: VoicePrint] = [:]) -> Transcript {
        guard !spans.isEmpty else { return transcript }
        var cursor = 0
        var labels: [Int: String] = [:]
        var words = transcript.words
        for i in words.indices {
            let mid = words[i].start + words[i].duration * 0.5
            while cursor + 1 < spans.count && mid > (spans[cursor].end + spans[cursor + 1].start) / 2 {
                cursor += 1
            }
            let id = spans[cursor].voice
            let prefix = source == "You" ? "Mic" : (source ?? "Speaker")
            if labels[id] == nil { labels[id] = "\(prefix) \(labels.count + 1)" }
            words[i].speaker = labels[id]
        }
        if labels.count == 1, let id = labels.keys.first {
            guard let voice = voices[id], voice.usable else { return transcript }
            let role = source ?? "Speaker 1"
            labels[id] = role
            for i in words.indices { words[i].speaker = role }
        }
        var result = meetingTranscript(turns(words))
        for (id, label) in labels { result.voices[label] = voices[id] }
        return result
    }

    private func recognizeFile(_ mediaURL: URL, locale: Locale?, vocabulary: [String], source: String? = nil,
                               progress: @escaping (Double) -> Void, status: @escaping (String) -> Void) async throws -> Transcript {
        let languages: [Locale]
        let preferred = Locale.preferredLanguages.map(Locale.init(identifier:))
        if let locale {
            languages = [locale]
        } else if #available(macOS 26, *) {
            languages = await Self.candidates(preferred: preferred, installed: SpeechTranscriber.installedLocales,
                                              supported: SpeechTranscriber.supportedLocales)
        } else {
            guard await Self.requestAuthorization() else { throw TranscribeError.notAuthorized }
            let local = Self.supportedLocales().filter { SFSpeechRecognizer(locale: $0)?.supportsOnDeviceRecognition == true }
            languages = Self.candidates(preferred: preferred, installed: local, supported: local)
        }
        guard !languages.isEmpty else { throw TranscribeError.recognizerUnavailable }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MangoSpeech-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let speechPortion = speakerModels == nil ? 1.0 : 0.8
        var passes: [Transcript] = []
        var failure: Error?
        for (index, language) in languages.enumerated() {
            try Task.checkCancellation()
            let report: (Double) -> Void = { progress(speechPortion * (Double(index) + $0) / Double(languages.count)) }
            do {
                let pass: Transcript
                if #available(macOS 26, *) {
                    pass = try await transcribeModern(mediaURL, locale: language, vocabulary: vocabulary,
                                                       folder: folder, progress: report, status: status)
                } else {
                    pass = try await transcribeLegacy(mediaURL, locale: language, vocabulary: vocabulary, progress: report)
                }
                let code = language.language.languageCode?.identifier
                let words = pass.words.map { word in
                    var tagged = word
                    tagged.language = code
                    return tagged
                }
                passes.append(Transcript(text: pass.text, words: words, srt: pass.srt))
            } catch {
                if Task.isCancelled || (error as? TranscribeError)?.isCancelled == true { throw TranscribeError.cancelled }
                guard locale == nil else { throw error }
                failure = error
                status("")
                Log.write("TRANSCRIBE skipped unavailable model \(language.identifier)")
            }
            report(1)
        }
        try Task.checkCancellation()
        guard !passes.isEmpty else { throw failure ?? TranscribeError.recognizerUnavailable }
        let result = try await Self.multilingual(passes)
        defer { status(""); progress(1) }
        guard let speakerModels else { return result }
        status("Finding speakers…")
        do {
            let audio = folder.appendingPathComponent("16000.0-1.wav")
            if !FileManager.default.fileExists(atPath: audio.path) {
                try await Task.detached(priority: .utility) {
                    let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
                    try Self.convertAudio(mediaURL, to: audio, format: format)
                }.value
            }
            let analysis = try await VoiceDetector(folder: speakerModels).detect(audio)
            try Task.checkCancellation()
            let gaps = Self.missingSpeech(in: analysis.spans, words: result.words)
            var checked = result
            if !gaps.isEmpty {
                status("Checking missed speech…")
                checked = try await recoverSpeech(in: audio, gaps: gaps, transcript: result,
                                                  languages: languages, vocabulary: vocabulary)
                try Task.checkCancellation()
            }
            return Self.assignVoices(checked, spans: analysis.spans, source: source, voices: analysis.voices)
        } catch {
            if Task.isCancelled { throw TranscribeError.cancelled }
            Log.write("TRANSCRIBE voice grouping unavailable, retaining source labels")
            return result
        }
    }

    /// Library-only edits may happen after relaunch. Recompute just the
    /// selected preview from the original file, never cache unselected voices.
    func voiceForEnrollment(_ sample: VoiceSample, movie: URL) async throws -> VoicePrint {
        guard let speakerModels, sample.duration >= 2 else { throw VoiceProfiles.ProfileError.unclear }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MangoVoice-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let clip = try await sample.clip(from: movie, example: true)
        let raw = folder.appendingPathComponent("sample.m4a")
        let wav = folder.appendingPathComponent("sample.wav")
        try await Self.exportAudio(from: clip, range: CMTimeRange(start: .zero, duration: clip.duration), to: raw)
        try await Task.detached(priority: .utility) {
            let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
            try Self.convertAudio(raw, to: wav, format: format)
        }.value
        let result = try await VoiceDetector(folder: speakerModels).detect(wav)
        guard Set(result.spans.map(\.voice)).count == 1, let voice = result.voices.values.first,
              voice.usable else { throw VoiceProfiles.ProfileError.unclear }
        return voice
    }

    /// Free bytes on the volume backing the temp directory, where extracted /
    /// resampled audio is staged during transcription.
    nonisolated private static func freeDiskBytes() -> Int64 {
        let url = FileManager.default.temporaryDirectory
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let bytes = v.volumeAvailableCapacity {
            return Int64(bytes)
        }
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
        return (attrs?[.systemFreeSize] as? Int64) ?? .max
    }

    /// Languages the on-device recognizer can handle — used to populate the
    /// language picker so the user can match the transcript to the spoken language.
    static func supportedLocales() -> [Locale] {
        let locales = SFSpeechRecognizer.supportedLocales().map { Locale(identifier: $0.identifier) }
        // De-dupe by identifier and sort by localized display name.
        var seen = Set<String>()
        let unique = locales.filter { seen.insert($0.identifier).inserted }
        return unique.sorted { languageName($0) < languageName($1) }
    }

    // MARK: - Modern path (macOS 26+) — fully offline, downloads the model once

    @available(macOS 26, *)
    private func transcribeModern(_ mediaURL: URL,
                                  locale: Locale,
                                  vocabulary: [String],
                                  folder: URL,
                                  progress: @escaping (Double) -> Void,
                                  status: @escaping (String) -> Void) async throws -> Transcript {
        // 1. Resolve a locale the on-device transcriber can actually handle.
        let preferred = locale
        let supported = await SpeechTranscriber.supportedLocales
        guard let locale = Self.bestSupportedLocale(for: preferred, in: supported) else {
            throw TranscribeError.recognizerUnavailable
        }
        let langName = Self.languageName(locale)

        // `result.range` times each phrase; `.audioTimeRange` additionally times
        // every word (per-run attribute on `result.text`) for timestamped output.
        let transcriber = SpeechTranscriber(locale: locale,
                                            transcriptionOptions: [],
                                            reportingOptions: [],
                                            attributeOptions: [.audioTimeRange, .transcriptionConfidence])

        // 2. Make sure the model is on disk. This is the ONLY networked step, and
        //    only the very first time for a given language.
        let installed = await SpeechTranscriber.installedLocales
        let haveModel = installed.contains { $0.identifier(.bcp47) == locale.identifier(.bcp47) }
        if !haveModel {
            try await Self.installModel(for: locale, transcriber: transcriber,
                                        langName: langName, status: status)
        }
        status("")

        // 3. Extract the full audio track to a temp file AVAudioFile can read
        //    (this also handles video containers like .mov/.mp4 uniformly).
        let asset = AVURLAsset(url: mediaURL)
        guard try await asset.loadTracks(withMediaType: .audio).first != nil else {
            throw TranscribeError.noAudioTrack
        }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw TranscribeError.noAudioTrack }

        // 4. Convert to the analyzer's preferred format (typically 16 kHz mono).
        //    CRITICAL: analyzeSequence(from:) does NOT resample or downmix — feed
        //    it 48 kHz stereo and it silently returns zero results. So convert the
        //    extracted audio explicitly first.
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: nil)
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = vocabulary
            try? await analyzer.setContext(context)
        }
        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            ?? AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        // Reuse the decoded recording across models with the same input format.
        let audioURL = folder.appendingPathComponent("\(targetFormat.sampleRate)-\(targetFormat.channelCount).wav")
        if !FileManager.default.fileExists(atPath: audioURL.path) {
            let rawURL = folder.appendingPathComponent("audio.m4a")
            let range = CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600))
            try await Self.exportAudio(from: mediaURL, range: range, to: rawURL)
            let prepared = folder.appendingPathComponent("preparing.wav")
            try await Task.detached(priority: .utility) {
                try Self.convertAudio(rawURL, to: prepared, format: targetFormat, fallback: mediaURL)
            }.value
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: prepared, to: audioURL)
        }

        let audioFile = try AVAudioFile(forReading: audioURL)
        return try await analyze(audioFile, duration: duration, transcriber: transcriber,
                                 analyzer: analyzer, locale: locale, progress: progress)
    }

    @available(macOS 26, *)
    func analyze(_ audioFile: AVAudioFile, duration: Double, transcriber: SpeechTranscriber,
                 analyzer: SpeechAnalyzer, locale: Locale, progress: @escaping (Double) -> Void) async throws -> Transcript {
        let collector = Task { () throws -> (segments: [Segment], words: [Segment]) in
            var segs: [Segment] = []
            var words: [Segment] = []
            for try await result in transcriber.results {
                guard result.isFinal else { continue }
                let start = result.range.start.seconds
                let end = result.range.end.seconds
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    segs.append(Segment(start: start, duration: max(0, end - start), text: text))
                    words += Self.timedWords(in: result.text, start: start, end: end)
                }
                if duration > 0 { progress(min(1, max(0, end / duration))) }
            }
            return (segs, words)
        }

        do {
            try await withTaskCancellationHandler {
                _ = try await analyzer.analyzeSequence(from: audioFile)
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } onCancel: {
                collector.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            if error is CancellationError || Task.isCancelled { throw TranscribeError.cancelled }
            throw TranscribeError.failed(FriendlyError.describe(error))
        }

        let (segments, words) = try await collector.value
        progress(1)

        let fullText = segments.map(\.text).joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cues = segments.map { (start: $0.start, end: $0.start + max($0.duration, 0.5), text: $0.text, language: $0.language) }
        Log.write("TRANSCRIBE(modern) ok — \(segments.count) segments, locale=\(locale.identifier(.bcp47))")
        return Transcript(text: fullText, words: words, srt: Self.srt(cues: cues))
    }

    /// Download + install the on-device model for `locale`, reporting progress via
    /// `status`. Throws `.modelNotInstalled` if we're offline (or it otherwise fails).
    @available(macOS 26, *)
    private static func installModel(for locale: Locale,
                                     transcriber: SpeechTranscriber,
                                     langName: String,
                                     status: @escaping (String) -> Void) async throws {
        status("Downloading \(langName) speech model…")
        // Keep the asset allocated to us (best-effort — ignore the reservation limit).
        _ = try? await AssetInventory.reserve(locale: locale)
        do {
            guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else {
                return // Nothing to install — model already present.
            }
            // Surface download progress so the first run doesn't look frozen.
            let poll = Task { @MainActor in
                while !Task.isCancelled {
                    let pct = Int((request.progress.fractionCompleted * 100).rounded())
                    status(pct > 0 ? "Downloading \(langName) speech model… \(pct)%"
                                   : "Downloading \(langName) speech model…")
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            }
            defer { poll.cancel() }
            try await request.downloadAndInstall()
        } catch {
            if Task.isCancelled { throw TranscribeError.cancelled }
            // Most common cause: no internet on the first-ever run for this language.
            Log.write("model install failed for \(locale.identifier(.bcp47)): \(error.localizedDescription)")
            throw TranscribeError.modelNotInstalled(langName)
        }
    }

    @available(macOS 26, *)
    private static func bestSupportedLocale(for preferred: Locale, in supported: [Locale]) -> Locale? {
        let want = preferred.identifier(.bcp47)
        if let exact = supported.first(where: { $0.identifier(.bcp47) == want }) { return exact }
        // Fall back to a same-language match (e.g. "de" matches "de-DE").
        let lang = preferred.language.languageCode?.identifier
        if let lang, let byLang = supported.first(where: { $0.language.languageCode?.identifier == lang }) {
            return byLang
        }
        return nil
    }

    /// Split one final result into timed words using the per-run `audioTimeRange`.
    /// Punctuation is glued onto the word before it. If the engine gave no word
    /// timing, spread the words evenly across the phrase (`start`…`end`).
    @available(macOS 26, *)
    private static func timedWords(in text: AttributedString, start: Double, end: Double) -> [Segment] {
        var words: [Segment] = []
        var untimed = ""
        for run in text.runs {
            let piece = String(text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            let isPunctuation = piece.unicodeScalars.allSatisfy { CharacterSet.punctuationCharacters.contains($0) }
            if isPunctuation, let last = words.popLast() {
                words.append(Segment(start: last.start, duration: last.duration, text: last.text + piece, confidence: last.confidence))
            } else if let r = run.audioTimeRange, r.start.seconds.isFinite {
                words.append(Segment(start: r.start.seconds, duration: max(0, r.duration.seconds),
                                     text: untimed.isEmpty ? piece : untimed + " " + piece,
                                     confidence: Double(run.transcriptionConfidence ?? 0.5)))
                untimed = ""
            } else if let last = words.popLast() {
                words.append(Segment(start: last.start, duration: last.duration, text: last.text + " " + piece, confidence: last.confidence))
            } else {
                untimed += untimed.isEmpty ? piece : " " + piece
            }
        }
        if words.isEmpty {
            let plain = (untimed.isEmpty ? String(text.characters) : untimed)
                .split(whereSeparator: \.isWhitespace).map(String.init)
            guard !plain.isEmpty else { return [] }
            let step = max(0, end - start) / Double(plain.count)
            return plain.enumerated().map { Segment(start: start + Double($0.offset) * step, duration: step, text: $0.element) }
        }
        if !untimed.isEmpty, let last = words.popLast() {
            words.append(Segment(start: last.start, duration: last.duration, text: last.text + " " + untimed, confidence: last.confidence))
        }
        return words
    }

    private static func languageName(_ locale: Locale) -> String {
        let code = locale.language.languageCode?.identifier ?? locale.identifier
        return Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? locale.identifier
    }

    // MARK: - Legacy path (macOS 15–25) — SFSpeechRecognizer, forced on-device

    /// Prompt for permission once. Returns true if we're allowed to transcribe.
    static func requestAuthorization() async -> Bool {
        if SFSpeechRecognizer.authorizationStatus() == .authorized { return true }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
    }

    private func transcribeLegacy(_ mediaURL: URL,
                                  locale: Locale,
                                  vocabulary: [String],
                                  progress: @escaping (Double) -> Void) async throws -> Transcript {
        guard await Self.requestAuthorization() else { throw TranscribeError.notAuthorized }

        guard let recognizer = SFSpeechRecognizer(locale: locale)
                ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            throw TranscribeError.recognizerUnavailable
        }
        // Never silently use Apple's servers — that's the whole point. If the
        // on-device model isn't present, say so instead of needing Wi-Fi.
        guard recognizer.supportsOnDeviceRecognition else {
            throw TranscribeError.modelNotInstalled(Self.languageName(recognizer.locale))
        }

        let asset = AVURLAsset(url: mediaURL)
        guard try await asset.loadTracks(withMediaType: .audio).first != nil else {
            throw TranscribeError.noAudioTrack
        }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw TranscribeError.noAudioTrack }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MangoLoom-STT-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        var segments: [Segment] = []
        var pieces: [String] = []
        let chunks = max(1, Int(ceil(duration / Self.chunkSeconds)))

        for i in 0 ..< chunks {
            if Task.isCancelled { throw TranscribeError.cancelled }
            let start = Double(i) * Self.chunkSeconds
            let len = min(Self.chunkSeconds, duration - start)
            let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                    duration: CMTime(seconds: len, preferredTimescale: 600))
            let chunkURL = tmpDir.appendingPathComponent("chunk-\(i).m4a")
            do {
                try await Self.exportAudio(from: mediaURL, range: range, to: chunkURL)
                let result = try await Self.recognize(chunkURL, recognizer: recognizer, vocabulary: vocabulary)
                let best = result.bestTranscription
                if !best.formattedString.isEmpty { pieces.append(best.formattedString) }
                for seg in best.segments {
                    segments.append(Segment(start: start + seg.timestamp,
                                            duration: seg.duration, text: seg.substring, confidence: Double(seg.confidence)))
                }
            } catch {
                // A silent or unreadable chunk shouldn't kill the whole transcript.
                Log.write("transcribe chunk \(i) skipped: \(error.localizedDescription)")
            }
            progress(Double(i + 1) / Double(chunks))
        }

        let fullText = pieces.joined(separator: " ")
        Log.write("TRANSCRIBE(legacy) ok — \(segments.count) segments, onDevice=true")
        return Transcript(text: fullText, words: segments, srt: Self.srt(cues: Self.wordCues(segments)))
    }

    private static func recognize(_ url: URL, recognizer: SFSpeechRecognizer,
                                  vocabulary: [String]) async throws -> SFSpeechRecognitionResult {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<SFSpeechRecognitionResult, Error>) in
            let request = SFSpeechURLRecognitionRequest(url: url)
            request.shouldReportPartialResults = false
            request.requiresOnDeviceRecognition = true   // always offline
            if !vocabulary.isEmpty { request.contextualStrings = vocabulary }
            recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    cont.resume(returning: result)
                } else if let error {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Shared helpers

    /// Extract the audio track for `range` without re-encoding it when possible.
    /// Re-encoding AAC → AAC through `AVAssetExportPresetAppleM4A` is a second
    /// lossy generation on top of the source's own compression — on already
    /// marginal audio (long calls, accents, quiet/background noise) that extra
    /// generation loss is enough to visibly degrade recognition, showing up as
    /// dropped letters/syllables throughout the transcript. Passthrough just
    /// copies the existing AAC frames, so try it first and only fall back to a
    /// re-encode for the rare source the container can't hold as-is.
    private static func exportAudio(from videoURL: URL, range: CMTimeRange, to url: URL) async throws {
        try await exportAudio(from: AVURLAsset(url: videoURL), range: range, to: url)
    }

    private static func exportAudio(from asset: AVAsset, range: CMTimeRange, to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        try Task.checkCancellation()
        let preset = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) != nil
            ? AVAssetExportPresetPassthrough : AVAssetExportPresetAppleM4A
        guard let export = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw TranscribeError.failed("Couldn't read the recording's audio.")
        }
        export.timeRange = range
        do {
            try await export.export(to: url, as: .m4a)
        } catch where preset == AVAssetExportPresetPassthrough {
            // Passthrough can refuse an odd source (e.g. non-AAC codec in an .m4a
            // container) — fall back to the re-encoding preset rather than fail.
            try? FileManager.default.removeItem(at: url)
            guard let fallback = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                throw TranscribeError.failed("Couldn't read the recording's audio.")
            }
            fallback.timeRange = range
            try await fallback.export(to: url, as: .m4a)
        }
    }

    /// Convert `input` audio to `format`'s sample rate + channel count as a
    /// Linear-PCM WAV, using the system `afconvert`. The on-device analyzer does
    /// NOT resample or downmix, so a 48 kHz stereo source must be reduced to
    /// (typically) 16 kHz mono here or it transcribes to nothing.
    /// `fallback`, when given, is retried as the input if `input` can't be read.
    /// Needed for codecs like Opus: an `AVAssetExportSession` passthrough copies
    /// the raw Opus packets into an `.m4a` container without decoding them, but
    /// `afconvert` can't open Opus-in-.m4a at all ("Couldn't open input file")
    /// even though it decodes the very same audio fine straight from the
    /// original `.ogg`/`.opus` source — so retry there instead of failing.
    nonisolated private static func convertAudio(_ input: URL, to output: URL, format: AVAudioFormat, fallback: URL? = nil) throws {
        do {
            try runAfconvert(input, to: output, format: format)
        } catch {
            guard let fallback, fallback != input else { throw error }
            Log.write("afconvert couldn't read \(input.lastPathComponent), retrying from source \(fallback.lastPathComponent)")
            try runAfconvert(fallback, to: output, format: format)
        }
    }

    nonisolated private static func runAfconvert(_ input: URL, to output: URL, format: AVAudioFormat) throws {
        try? FileManager.default.removeItem(at: output)
        let sampleRate = Int(format.sampleRate.rounded())
        let channels = max(1, Int(format.channelCount))
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        // -f WAVE -d LEI16@<rate> -c <channels>  → little-endian 16-bit PCM WAV
        proc.arguments = ["-f", "WAVE", "-d", "LEI16@\(sampleRate)", "-c", "\(channels)",
                          input.path, output.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              FileManager.default.fileExists(atPath: output.path) else {
            if freeDiskBytes() < 200_000_000 {
                throw TranscribeError.failed("Your disk is full — free up some space, then try again.")
            }
            throw TranscribeError.failed("Couldn't prepare the audio for transcription.")
        }
    }

    /// Group word-level segments into readable subtitle cues
    /// by language, sentence endings, short pauses or every 15 words.
    nonisolated static func wordCues(_ segments: [Segment]) -> [(start: Double, end: Double, text: String, language: String?)] {
        var cues: [(start: Double, end: Double, text: String, language: String?)] = []
        var words: [Segment] = []
        func flush() {
            guard let first = words.first, let last = words.last else { return }
            cues.append((first.start, last.start + last.duration,
                         words.map { $0.text }.joined(separator: " "), first.language))
            words = []
        }
        for seg in segments {
            if let last = words.last, last.language != seg.language || seg.start - (last.start + last.duration) > 0.8
                || seg.text == unclearSpeech || last.text == unclearSpeech { flush() }
            words.append(seg)
            if words.count >= 15 || ".!?。！？".contains(seg.text.last ?? " ") { flush() }
        }
        flush()
        return cues
    }

    /// Emit SubRip (.srt) from ready-made cues.
    nonisolated static func srt(cues: [(start: Double, end: Double, text: String, language: String?)]) -> String {
        func stamp(_ t: Double) -> String {
            let ms = max(0, Int((t * 1000).rounded()))
            return String(format: "%02d:%02d:%02d,%03d",
                          ms / 3_600_000, (ms % 3_600_000) / 60_000, (ms % 60_000) / 1000, ms % 1000)
        }
        let valid = cues.filter { !$0.text.isEmpty }
        var out = ""
        for (i, cue) in valid.enumerated() {
            out += "\(i + 1)\n\(stamp(cue.start)) --> \(stamp(max(cue.end, cue.start + 0.5)))\n\(cue.text)\n\n"
        }
        return out
    }
}
