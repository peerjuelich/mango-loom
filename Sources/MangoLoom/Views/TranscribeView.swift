import SwiftUI
import Foundation
import UniformTypeIdentifiers

/// State for the inline Transcribe section. AppDelegate owns this, runs the
/// on-device transcription, and updates it; the view just reflects it.
@MainActor
final class TranscribeModel: ObservableObject {
    enum Phase { case idle, running, done, failed }
    @Published var phase: Phase = .idle
    @Published var fileName = ""
    @Published var progress: Double = 0
    @Published var statusText = ""          // e.g. a first-run model download
    @Published var transcript = ""          // shown/copied/saved (after corrections)
    @Published var rawTranscript = ""       // the engine's raw output
    @Published var rawWords: [Transcriber.Segment] = []      // word timings behind rawTranscript
    @Published var includeTimestamps = false                 // "[01:23] …" per second instead of one block
    @Published private(set) var stampedLines: [(stamp: String, text: String)] = []
    @Published var corrections = ""         // "wrong = right" rules, one per line
    @Published var vocabulary = ""          // names/jargon to recognize, comma- or newline-separated
    @Published var errorMessage = ""
    @Published var copied = false
    @Published var availableLocales: [Locale] = []
    @Published var selectedLocale: Locale = .current

    var currentURL: URL?
    private(set) var runID = UUID()
    var rawSubtitles = ""
    var subtitles: String {
        // Apply corrections only to cue body lines, never IDs or timing.
        rawSubtitles.components(separatedBy: "\n\n").map { cue in
            let lines = cue.components(separatedBy: "\n")
            guard lines.count >= 3 else { return cue }
            return (Array(lines.prefix(2)) + lines.dropFirst(2).map {
                Self.corrected($0, with: corrections)
            }).joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    // Wired by AppDelegate.
    var onPickFile: (() -> Void)?
    var onStart: ((URL, Locale) -> Void)?   // transcribe a file in a language
    var onCancel: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSaveToDownloads: (() -> Void)?
    var onSaveSubtitles: (() -> Void)?
    var onCorrectionsChanged: ((String) -> Void)?
    var onVocabularyChanged: ((String) -> Void)?
    var onTimestampsChanged: ((Bool) -> Void)?

    func cancel() {
        onCancel?()
        reset()
    }

    func reset() {
        runID = UUID()
        fileName = ""
        currentURL = nil
        rawSubtitles = ""
        onSaveToDownloads = nil
        onSaveSubtitles = nil
        onCopy = nil
        phase = .idle; progress = 0; statusText = ""
        transcript = ""; rawTranscript = ""; rawWords = []; stampedLines = []
        errorMessage = ""; copied = false
    }

    /// Re-apply the correction rules to the raw transcript (live, no re-transcribe).
    func applyCorrectionsNow() {
        copied = false
        rebuildTranscript()
        onCorrectionsChanged?(corrections)
    }

    func timestampsToggled() {
        rebuildTranscript()
        copied = false
        onTimestampsChanged?(includeTimestamps)
    }

    /// Rebuild the shown/copied/saved text from the raw output — plain, or one
    /// timestamped line per second of speech — with the correction rules applied.
    func rebuildTranscript() {
        let lines = Self.secondLines(from: rawWords)
        let hours = (lines.last?.start ?? 0) >= 3600
        stampedLines = lines.map {
            (Self.stamp($0.start, hours: hours), Self.corrected($0.text, with: corrections))
        }
        if includeTimestamps && !stampedLines.isEmpty {
            transcript = stampedLines.map { "[\($0.stamp)] \($0.text)" }.joined(separator: "\n")
        } else {
            transcript = Self.corrected(rawTranscript, with: corrections)
        }
    }

    static func meetingTranscriptURL(for movie: URL) -> URL {
        movie.deletingPathExtension().appendingPathExtension("transcript.txt")
    }

    static func saveMeetingTranscript(_ transcript: Transcriber.Transcript, for movie: URL,
                                      corrections: String) throws -> URL {
        let hours = transcript.words.contains { $0.start >= 3600 }
        let body = transcript.words.map { cue in
            let time = stamp(cue.start, hours: hours)
            let text = corrected(cue.text, with: corrections)
            return "[\(time)] \(cue.speaker ?? "Audio"): \(text)"
        }.joined(separator: "\n")
        let file = RecordingController.unusedURL(meetingTranscriptURL(for: movie))
        try Data(body.utf8).write(to: file, options: .withoutOverwriting)
        return file
    }

    /// Second-by-second: every second in which something is said gets its own
    /// line with the words that start in it. Silent seconds are skipped.
    static func secondLines(from words: [Transcriber.Segment]) -> [(start: Double, text: String)] {
        var out: [(start: Double, text: String)] = []
        for word in words {
            let second = Double(max(0, Int(word.start)))
            if let speaker = word.speaker {
                out.append((second, speaker + ": " + word.text))
            } else if let last = out.last, last.start == second {
                out[out.count - 1].text += " " + word.text
            } else {
                out.append((second, word.text))
            }
        }
        return out
    }

    /// "01:23", or "1:02:03" when the transcript runs past an hour.
    static func stamp(_ seconds: Double, hours: Bool) -> String {
        let s = max(0, Int(seconds))
        return hours ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                     : String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// Apply "wrong = right" rules (one per line) as whole-word, case-insensitive
    /// replacements — e.g. "NADN = n8n" fixes mis-heard brand terms.
    static func corrected(_ text: String, with corrections: String) -> String {
        var out = text
        for rawLine in corrections.split(whereSeparator: \.isNewline) {
            let line = rawLine.replacingOccurrences(of: "→", with: "=")
                              .replacingOccurrences(of: "->", with: "=")
            guard let eq = line.firstIndex(of: "=") else { continue }
            let wrong = line[..<eq].trimmingCharacters(in: .whitespaces)
            let right = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !wrong.isEmpty else { continue }
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: wrong) + "\\b"
            if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                                  withTemplate: NSRegularExpression.escapedTemplate(for: right))
            }
        }
        return out
    }

    /// Parse the free-form "names & jargon" field into individual phrases, split
    /// on commas or newlines — the form the recognizer's vocabulary hint wants.
    static func parsedVocabulary(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

/// The Transcribe section of the main window — pick or drop a video/audio file,
/// choose the spoken language, and get an on-device transcript.
struct TranscribePane: View {
    @ObservedObject var model: TranscribeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionHeader(title: "Transcribe",
                          subtitle: "On-device · no internet, no cost")

            switch model.phase {
            case .idle:    dropZone
            case .running: runningView
            case .failed:  failedView
            case .done:
                GeometryReader { available in
                    ScrollView {
                        doneView.frame(minHeight: available.size.height, alignment: .top)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Idle — choose / drop a file

    private var dropZone: some View {
        VStack(alignment: .leading, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .foregroundStyle(.secondary.opacity(0.5))
                VStack(spacing: 10) {
                    Image(systemName: "square.and.arrow.down.on.square")
                        .font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("Drop a video or audio file here").font(.headline)
                    Text("…or choose one below. Everything stays on your Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button {
                        model.onPickFile?()
                    } label: {
                        Label("Choose File…", systemImage: "folder")
                    }
                    .buttonStyle(.borderedProminent).tint(.orange)
                    .padding(.top, 4)
                }
                .padding(28)
            }
            .frame(height: 220)
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first else { return false }
                model.onStart?(url, model.selectedLocale)
                return true
            }

            languageBar(caption: "Pick the language spoken in the file.")
        }
    }

    // MARK: Running

    private var runningView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.fileName).font(.headline).lineLimit(1)
            if model.statusText.isEmpty {
                ProgressView(value: model.progress)
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill").foregroundStyle(.green)
                    Text("Transcribing on your Mac — \(Int(model.progress * 100))%")
                    Spacer()
                    Button("Cancel") { model.cancel() }.buttonStyle(.link)
                }
            } else {
                ProgressView()
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(.blue)
                    Text(model.statusText)
                    Spacer()
                    Button("Cancel") { model.cancel() }.buttonStyle(.link)
                }
                Text("One-time download · afterwards it works fully offline.")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
    }

    // MARK: Failed

    private var failedView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                Text(model.errorMessage).fixedSize(horizontal: false, vertical: true)
            }
            languageBar(caption: "Wrong language? Pick it and try again.")
            Button("Start over") { model.reset() }.buttonStyle(.link)
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
    }

    // MARK: Done

    private var doneView: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Title + stats + new
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.fileName).font(.title3.bold()).lineLimit(1)
                    Label(transcriptStats, systemImage: "text.alignleft")
                        .font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
                }
                Spacer()
                Toggle(isOn: $model.includeTimestamps) {
                    Label("Timestamps", systemImage: "clock")
                }
                .toggleStyle(.button).controlSize(.large)
                .disabled(model.stampedLines.isEmpty)
                .help("Show the transcript second by second — included when you copy or download.")
                .onChange(of: model.includeTimestamps) { _, _ in model.timestampsToggled() }
                Button { model.reset() } label: { Label("New", systemImage: "plus") }
                    .buttonStyle(.bordered).controlSize(.large)
            }

            // Transcript reading card
            ScrollView {
                transcriptText
                    .font(.system(size: 15))
                    .lineSpacing(7)
                    .textSelection(.enabled)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
            }
            .frame(maxWidth: .infinity, minHeight: 130, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.06)))

            // Actions
            HStack(spacing: 10) {
                Button {
                    model.onCopy?(); model.copied = true
                } label: {
                    Label(model.copied ? "Copied" : "Copy text",
                          systemImage: model.copied ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(.orange).controlSize(.large)
                Button { model.onSaveToDownloads?() } label: {
                    Label("Download .txt", systemImage: "arrow.down.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered).controlSize(.large)
                Button("Save .srt") { model.onSaveSubtitles?() }
                    .buttonStyle(.bordered).controlSize(.large)
                    .disabled(model.rawSubtitles.isEmpty)
            }

            Divider().padding(.top, 2)
            HStack(spacing: 8) {
                Image(systemName: "globe").foregroundStyle(.secondary)
                Picker("", selection: $model.selectedLocale) {
                    ForEach(model.availableLocales, id: \.identifier) { loc in
                        Text(Self.languageName(loc)).tag(loc)
                    }
                }
                .labelsHidden().frame(maxWidth: 320)
                Button {
                    if let url = model.currentURL { model.onStart?(url, model.selectedLocale) }
                } label: { Label("Re-transcribe", systemImage: "arrow.clockwise") }
                .buttonStyle(.bordered)
                .disabled(model.currentURL == nil)
                Spacer()
            }

            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Fix mis-heard words. One per line, e.g.  NADN = n8n")
                        .font(.caption2).foregroundStyle(.secondary)
                    TextEditor(text: $model.corrections)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(height: 58)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.08)))
                        .onChange(of: model.corrections) { _, _ in model.applyCorrectionsNow() }
                }
                .padding(.top, 4)
            } label: {
                Label("Auto-corrections", systemImage: "textformat.abc").font(.caption)
            }

            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Names, brands, or jargon Mango Loom keeps mishearing — comma- or "
                         + "newline-separated, e.g.  Kubernetes, Acme Corp, Dr. Okafor\n"
                         + "Helps the recognizer get them right from the start. Takes effect on the next transcribe.")
                        .font(.caption2).foregroundStyle(.secondary)
                    TextEditor(text: $model.vocabulary)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(height: 58)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.08)))
                        .onChange(of: model.vocabulary) { _, text in model.onVocabularyChanged?(text) }
                }
                .padding(.top, 4)
            } label: {
                Label("Names & jargon", systemImage: "person.text.rectangle").font(.caption)
            }
        }
    }

    /// The reading-card text. With timestamps on, the stamps are drawn quieter
    /// than the speech so the lines still read naturally; the characters are
    /// exactly what Copy / Download produce.
    private var transcriptText: Text {
        guard model.includeTimestamps, !model.stampedLines.isEmpty else {
            return Text(model.transcript.isEmpty ? "(No speech detected.)" : model.transcript)
        }
        var out = AttributedString()
        for (i, p) in model.stampedLines.enumerated() {
            if i > 0 { out += AttributedString("\n") }
            var stamp = AttributedString("[\(p.stamp)]")
            stamp.font = .system(size: 13, weight: .medium).monospacedDigit()
            stamp.foregroundColor = .secondary
            out += stamp
            out += AttributedString(" " + p.text)
        }
        return Text(out)
    }

    private var transcriptStats: String {
        let words = model.rawTranscript.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).count
        let mins = max(1, Int((Double(words) / 150.0).rounded()))
        return "\(words) words · ~\(mins) min read"
    }

    // MARK: Language selector + (re)transcribe

    @ViewBuilder
    private func languageBar(caption: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let caption { Text(caption).font(.caption).foregroundStyle(.secondary) }
            HStack(spacing: 8) {
                Image(systemName: "globe").foregroundStyle(.secondary)
                Picker("", selection: $model.selectedLocale) {
                    ForEach(model.availableLocales, id: \.identifier) { loc in
                        Text(Self.languageName(loc)).tag(loc)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 200)
                if model.phase == .done || model.phase == .failed {
                    Button {
                        if let url = model.currentURL { model.onStart?(url, model.selectedLocale) }
                    } label: {
                        Label("Re-transcribe", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.currentURL == nil)
                }
                Spacer()
            }
        }
    }

    private static func languageName(_ l: Locale) -> String {
        Locale.current.localizedString(forIdentifier: l.identifier) ?? l.identifier
    }
}
