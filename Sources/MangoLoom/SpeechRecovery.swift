import AVFoundation
import Speech

extension Transcriber {
    nonisolated static let unclearSpeech = "[Unclear speech]"

    struct SpeechGap {
        let range: Range<Double>
        let language: String?
        var duration: Double { range.upperBound - range.lowerBound }
    }

    /// Both streams are in source time. A long pause alone isn't a missing line.
    /// Include speech before the first word and after the last, even on an empty pass.
    nonisolated static func missingSpeech(in spans: [VoiceDetector.Span], words: [Segment]) -> [SpeechGap] {
        var gaps: [SpeechGap] = []
        var cursor = 0
        var covered = 0.0
        for span in spans {
            let start = max(covered, span.start)
            guard span.end > start else { continue }
            while cursor < words.count, words[cursor].start + words[cursor].duration <= start { cursor += 1 }
            var position = start
            var index = cursor
            func appendGap(until end: Double) {
                // Allow for loose word boundaries and short pauses within a turn.
                let minimum = position == start && end == span.end ? 0.75 : 1.15
                guard end - position >= minimum else { return }
                let before = index > 0 ? words[index - 1].language : nil
                let after = index < words.count ? words[index].language : nil
                gaps.append(SpeechGap(range: position..<end, language: before ?? after))
            }
            while index < words.count, words[index].start < span.end {
                let word = words[index]
                appendGap(until: word.start)
                position = max(position, word.start + word.duration)
                index += 1
            }
            appendGap(until: span.end)
            covered = span.end
        }
        return gaps
    }

    /// Keep only words in the hole. The extra audio at either end is context,
    /// and must never replace or duplicate text from the original pass.
    nonisolated static func recoveredWords(_ retry: [Segment], offset: Double, gap: SpeechGap) -> [Segment] {
        retry.compactMap { word in
            let start = offset + word.start
            guard gap.range.contains(start + word.duration / 2),
                  word.text.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
            let lower = max(start, gap.range.lowerBound)
            let upper = min(start + word.duration, gap.range.upperBound)
            guard upper > lower else { return nil }
            return Segment(start: lower, duration: upper - lower, text: word.text,
                           language: word.language ?? gap.language, confidence: word.confidence)
        }
    }

    func recoverSpeech(in audio: URL, gaps: [SpeechGap], transcript: Transcript,
                       languages: [Locale], vocabulary: [String]) async throws -> Transcript {
        var words = transcript.words
        // Bound the extra work on noisy, hour-long meetings. Unresolved regions
        // remain visible and playable even when a recognition model isn't available.
        let budget = min(32, max(6, Int((gaps.last?.range.upperBound ?? 0) / 120)))
        let longest = gaps.indices.sorted { gaps[$0].duration > gaps[$1].duration }
        let attempts = Set(longest.prefix(budget))
        let retryFile = audio.deletingLastPathComponent().appendingPathComponent("retry.wav")
        defer { try? FileManager.default.removeItem(at: retryFile) }
        for (i, gap) in gaps.enumerated() {
            try Task.checkCancellation()
            var recovered: [Segment] = []
            if #available(macOS 26, *), attempts.contains(i),
               let locale = languages.first(where: { $0.language.languageCode?.identifier == gap.language }) ?? languages.first {
                do {
                    recovered = try await retrySpeech(audio, file: retryFile, gap: gap,
                                                      locale: locale, vocabulary: vocabulary)
                } catch {
                    try Task.checkCancellation()
                    // A failed retry must not discard a successful first pass.
                }
            }
            if recovered.isEmpty {
                words.append(Segment(start: gap.range.lowerBound, duration: gap.duration,
                                     text: Self.unclearSpeech, language: gap.language, confidence: 0))
            } else {
                words.append(contentsOf: recovered)
            }
        }
        words.sort { $0.start < $1.start }
        return Transcript(text: words.map(\.text).joined(separator: " "), words: words,
                          srt: Self.srt(cues: Self.wordCues(words)))
    }

    @available(macOS 26, *)
    private func retrySpeech(_ audio: URL, file: URL, gap: SpeechGap,
                             locale: Locale, vocabulary: [String]) async throws -> [Segment] {
        // The voice detector uses decoded 16 kHz mono PCM. Read only this turn,
        // with enough context for the recognizer to hear boundary syllables.
        let padding = gap.duration < 1.5 ? 0.4 : 1.5
        let offset = max(0, gap.range.lowerBound - padding)
        let duration = gap.range.upperBound + padding - offset
        guard duration < 60 else { return [] }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.audioTimeRange, .transcriptionConfidence])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = vocabulary
            try? await analyzer.setContext(context)
        }
        let input = try AVAudioFile(forReading: audio)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat,
                                             frameCapacity: AVAudioFrameCount(16000 * duration)) else { return [] }
        let frame = AVAudioFramePosition(offset * 16000)
        guard frame < input.length else { return [] }
        input.framePosition = frame
        try input.read(into: buffer)
        guard buffer.frameLength > 0 else { return [] }
        let output = try AVAudioFile(forWriting: file, settings: input.fileFormat.settings)
        try output.write(from: buffer)
        output.close()
        let pass = try await analyze(AVAudioFile(forReading: file), duration: duration,
                                     transcriber: transcriber, analyzer: analyzer, locale: locale, progress: { _ in })
        let recovered = Self.recoveredWords(pass.words, offset: Double(frame) / 16000, gap: gap)
        guard recovered.contains(where: { $0.confidence >= (recovered.count == 1 ? 0.7 : 0.45) }),
              gap.duration < 2.5 || recovered.count >= 2 else { return [] }
        return recovered
    }
}
