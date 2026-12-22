import Foundation
import NaturalLanguage

extension Transcriber {
    /// Compare one recognizer per language, preferring the user's regional variant.
    /// The order also breaks ties when two models recognize the same words.
    static func candidates(preferred: [Locale], installed: [Locale], supported: [Locale]) -> [Locale] {
        var seen = Set<String>()
        let ordered = preferred + [Locale(identifier: "en-US")] + installed.sorted { $0.identifier < $1.identifier }
        return ordered.compactMap { want in
            guard let code = want.language.languageCode?.identifier, seen.insert(code).inserted else { return nil }
            let matches = supported.filter { $0.language.languageCode?.identifier == code }
            return matches.first { $0.identifier(.bcp47) == want.identifier(.bcp47) }
                ?? matches.first { installed.contains($0) } ?? matches.first
        }
    }

    /// Several Apple models can also emit English, even with high confidence.
    /// Use the words around a sentence boundary as supporting evidence, never
    /// as the only signal or to infer the language of a whole recording.
    nonisolated private static func phraseScores(_ words: [Segment]) -> [Double] {
        var scores = words.map { 0.30 + 0.70 * $0.confidence }
        var start = 0
        for i in words.indices {
            let next = i + 1
            guard next == words.count || ".!?。！？".contains(words[i].text.last ?? " ")
                || words[next].start - words[i].start - words[i].duration > 0.5 || next - start >= 16
            else { continue }
            defer { start = next }
            guard next - start >= 4, let language = words[start].language else { continue }
            let sample = words[start..<next].map(\.text).joined(separator: " ")
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(sample)
            guard let guess = recognizer.dominantLanguage, guess.rawValue != language,
                  (recognizer.languageHypotheses(withMaximum: 1)[guess] ?? 0) > 0.75 else { continue }
            for j in start..<next { scores[j] *= 0.75 }
        }
        return scores
    }

    /// Align recognizers on the audio timeline, since they split words and sentences
    /// differently. Choose the most confident path, charging a small cost per switch
    /// so a single uncertain word doesn't normally change the surrounding language.
    nonisolated static func multilingual(_ passes: [Transcript]) async throws -> Transcript {
        let populated = passes.filter { !$0.words.isEmpty }
        guard populated.count > 1 else {
            return populated.first ?? passes.first ?? Transcript(text: "", words: [], srt: "")
        }
        let tracks = populated.map(\.words)
        let evidence = try tracks.map { track in
            try Task.checkCancellation()
            return phraseScores(track)
        }
        // A recognizer can stretch one uncertain token over several seconds
        // of speech it didn't understand. Don't let duration alone make that
        // language win or mask a gap between two confident phrases.
        let anchored = tracks.contains { $0.contains { $0.confidence >= 0.7 } }
        let count = tracks.count
        let ticks = 10.0
        let end = tracks.compactMap { $0.last }.map { $0.start + $0.duration }.max() ?? 0
        let length = max(1, Int(ceil(end * ticks)) + 1)
        var previous = [Int](repeating: 0, count: length * count)
        var scores = [Double](repeating: 0, count: count)
        var cursor = [Int](repeating: 0, count: count)
        var best = 0
        for tick in 0..<length {
            if tick.isMultiple(of: 1024) { try Task.checkCancellation() }
            let time = (Double(tick) + 0.5) / ticks
            let last = cursor[best]
            let atEnd = last < tracks[best].count && ".!?。！？".contains(tracks[best][last].text.last ?? " ")
                && tracks[best][last].start + tracks[best][last].duration <= time
            let switching = scores[best] - (atEnd ? 0.10 : 0.25) * ticks
            for i in tracks.indices {
                let words = tracks[i]
                while cursor[i] < words.count && words[cursor[i]].start + words[cursor[i]].duration <= time {
                    cursor[i] += 1
                }
                let source = scores[i] < switching ? best : i
                previous[tick * count + i] = source
                scores[i] = max(scores[i], switching)
                if cursor[i] < words.count, words[cursor[i]].start <= time {
                    let word = words[cursor[i]]
                    if !anchored || word.confidence >= 0.5 {
                        scores[i] += evidence[i][cursor[i]]
                    }
                }
            }
            best = scores.indices.max { scores[$0] < scores[$1] } ?? 0
        }

        var chosen = [Int](repeating: 0, count: length)
        for tick in chosen.indices.reversed() {
            chosen[tick] = best
            best = previous[tick * count + best]
        }
        // Each word belongs to the interval containing its midpoint. Preserve its
        // original timing, punctuation and language for captions and meeting turns.
        var words: [Segment] = []
        for (i, track) in tracks.enumerated() {
            for word in track {
                let midpoint = Int((word.start + word.duration / 2) * ticks)
                if chosen[min(length - 1, max(0, midpoint))] == i { words.append(word) }
            }
        }
        words.sort { $0.start < $1.start }
        // The two recognizers can place the same boundary word on opposite
        // sides of the switch. Merge only touching or overlapping matches.
        var merged: [Segment] = []
        for word in words {
            if let last = merged.last, last.language != word.language,
               last.start + last.duration + 0.001 >= word.start,
               last.text.caseInsensitiveCompare(word.text) == .orderedSame {
                let end = max(last.start + last.duration, word.start + word.duration)
                merged[merged.count - 1] = Segment(start: last.start, duration: end - last.start,
                    text: last.text, language: last.language, confidence: max(last.confidence, word.confidence))
            } else {
                merged.append(word)
            }
        }
        words = merged
        let cues = wordCues(words)
        return Transcript(text: words.map(\.text).joined(separator: " "), words: words, srt: srt(cues: cues))
    }
}
