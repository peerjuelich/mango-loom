import CryptoKit
import Foundation
import SwiftUI

struct MeetingSpeakers: Codable, Equatable {
    var you = "You"
    var call = "Call"
    var other: [String: String]?

    mutating func set(_ role: String, to value: String) {
        switch role {
        case "You": you = value
        case "Call": call = value
        default:
            if other == nil { other = [:] }
            other?[role] = value
        }
    }

    func label(_ role: String) -> String {
        switch role {
        case "You": return you
        case "Call": return call
        default: return other?[role] ?? role
        }
    }

    var valid: Bool {
        valid(for: ["You", "Call"] + (other?.keys.sorted() ?? []))
    }

    func valid(for roles: [String]) -> Bool {
        let names = roles.map(label)
        return Set(names.map { $0.lowercased() }).count == names.count && names.allSatisfy {
            !$0.isEmpty && $0.count <= 80 && !$0.contains(":") && !$0.contains(where: \.isNewline)
        }
    }
}

/// Store only the labels, file association and checksum in local preferences.
/// The transcript stays beside the movie. Never overwrite a user-edited copy.
@MainActor
struct MeetingDocument {
    private struct Saved: Codable {
        let speakers: MeetingSpeakers
        let filename: String
        let checksum: Data
        let samples: [VoiceSample]?
    }

    let movie: URL
    private let defaults: UserDefaults
    private let key: String

    init(_ movie: URL, defaults: UserDefaults = .standard) {
        self.movie = movie
        self.defaults = defaults
        let values = try? movie.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
        let identity = "\(movie.standardizedFileURL.path)|\(values?.creationDate?.timeIntervalSince1970 ?? 0)|\(values?.fileSize ?? 0)"
        key = "meeting." + Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }

    private var saved: Saved? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: data)
    }

    var speakers: MeetingSpeakers { saved?.speakers ?? MeetingSpeakers() }

    var samples: [VoiceSample] {
        if let samples = saved?.samples { return samples }
        // 1.23 files have whole-second timestamps and no stored preview ranges.
        guard let body = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        let labels = speakers
        var clips: [VoiceSample] = []
        for line in body.split(separator: "\n") {
            guard let end = line.firstIndex(of: "]"), line.first == "[" else { continue }
            let digits = line[line.index(after: line.startIndex)..<end].split(separator: ":").compactMap { Int($0) }
            guard (2...3).contains(digits.count), digits.allSatisfy({ (0...999).contains($0) }) else { continue }
            let start = Double(digits.reduce(0) { 60 * $0 + $1 })
            for (track, role) in ["Call", "You"].enumerated() where !clips.contains(where: { $0.role == role }) {
                if line[end...].hasPrefix("] \(labels.label(role)): ") {
                    clips.append(VoiceSample(.init(start: start, duration: 4, text: "", speaker: role, trackIndex: track)))
                }
            }
            if clips.count == 2 { break }
        }
        return clips
    }

    var file: URL {
        guard let name = saved?.filename, !name.contains("/"), name.hasSuffix(".txt") else {
            return TranscribeModel.meetingTranscriptURL(for: movie)
        }
        return movie.deletingLastPathComponent().appendingPathComponent(name)
    }

    func forget() { defaults.removeObject(forKey: key) }

    func write(_ body: String, speakers: MeetingSpeakers, update: Bool, samples: [VoiceSample]) throws -> URL {
        let data = Data(body.utf8)
        let destination: URL
        if update, let record = saved, let old = try? Data(contentsOf: file),
           Data(SHA256.hash(data: old)) == record.checksum {
            destination = file
            try data.write(to: destination, options: .atomic)
        } else {
            destination = RecordingController.unusedURL(TranscribeModel.meetingTranscriptURL(for: movie))
            try data.write(to: destination, options: .withoutOverwriting)
        }
        let record = Saved(speakers: speakers, filename: destination.lastPathComponent,
                           checksum: Data(SHA256.hash(data: data)), samples: samples)
        defaults.set(try JSONEncoder().encode(record), forKey: key)
        return destination
    }

    /// Library edits do not need recognition. Only rewrite the label immediately
    /// following each timestamp, even if names are swapped or spoken aloud.
    func rename(to names: MeetingSpeakers) throws -> URL {
        let original = speakers
        let clips = samples
        let roles = clips.isEmpty ? ["Call", "You"] : clips.map(\.role)
        guard names.valid(for: roles) else { throw RenameError() }
        let text = try String(contentsOf: file, encoding: .utf8)
        let lines = try text.components(separatedBy: "\n").map { line -> String in
            if line.isEmpty { return line }
            guard let time = line.range(of: #"^\[(?:\d+:)?\d\d:\d\d\] "#, options: .regularExpression) else {
                throw RenameError()
            }
            let speech = line[time.upperBound...]
            for role in roles {
                let prefix = original.label(role) + ": "
                if speech.hasPrefix(prefix) {
                    return String(line[time]) + names.label(role) + ": " + speech.dropFirst(prefix.count)
                }
            }
            throw RenameError()
        }
        return try write(lines.joined(separator: "\n"), speakers: names, update: true, samples: clips)
    }

    struct RenameError: LocalizedError {
        var errorDescription: String? { "Couldn’t read the speaker labels. Transcribe the original meeting again." }
    }
}

struct SpeakerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var names: MeetingSpeakers
    var movie: URL?
    var samples: [VoiceSample] = []
    var timeline: [VoiceSample] = []
    var save: (MeetingSpeakers) throws -> Void
    @StateObject private var preview = VoicePreview()

    private var roles: [String] { samples.isEmpty ? ["You", "Call"] : samples.map(\.role) }
    @State private var errorMessage = ""

    private var cleaned: MeetingSpeakers {
        var result = MeetingSpeakers()
        for role in roles {
            result.set(role, to: names.label(role).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Name speakers").font(.title2.bold())
            Text(samples.isEmpty ? "These names apply only to this recording." :
                 timeline.isEmpty ? "Listen to each voice, then type a name for this recording." :
                 "Play a sample or click a highlighted section to hear that part. Names apply to this recording.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                let length = timeline.map { $0.start + $0.duration }.max() ?? 0
                Grid(alignment: .leading, verticalSpacing: 10) {
                    ForEach(roles, id: \.self) { role in
                        GridRow {
                            if let movie, let sample = samples.first(where: { $0.role == role }) {
                                ListenButton(preview: preview, sample: sample, url: movie, example: true)
                                Text(TranscribeModel.stamp(sample.start, hours: sample.start >= 3600))
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            Text(role == "You" ? "Your microphone" : role == "Call" ? "Call audio" : role)
                            TextField(role, text: Binding(get: { names.label(role) },
                                                         set: { names.set(role, to: $0) }))
                        }
                        if let movie, !timeline.isEmpty {
                            VoiceTimeline(lines: timeline.filter { $0.role == role }, duration: length,
                                          movie: movie, preview: preview)
                        }
                    }
                }.padding(3)
            }
            .frame(height: min(300, CGFloat(roles.count * (timeline.isEmpty ? 42 : 69))))
            .textFieldStyle(.roundedBorder)
            if preview.failed { Text("Couldn’t play this line. Check the original file.").foregroundStyle(.red) }
            if !cleaned.valid(for: roles) {
                Text("Use distinct names of 1–80 characters, without colons or line breaks.").font(.caption)
            }
            if !errorMessage.isEmpty {
                Text(errorMessage).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Reset names") { names = MeetingSpeakers() }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do {
                        try save(cleaned)
                        dismiss()
                    } catch { errorMessage = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(!cleaned.valid(for: roles))
            }
        }
        .padding(24).frame(width: 490)
        .onDisappear { preview.stop() }
    }
}
