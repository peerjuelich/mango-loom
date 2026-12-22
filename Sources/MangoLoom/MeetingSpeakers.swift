import CryptoKit
import Foundation
import SwiftUI

struct MeetingSpeakers: Codable, Equatable {
    var you = "You"
    var call = "Call"

    func label(_ role: String) -> String {
        switch role {
        case "You": return you
        case "Call": return call
        default: return role
        }
    }

    var valid: Bool {
        you.caseInsensitiveCompare(call) != .orderedSame && [you, call].allSatisfy {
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

    var file: URL {
        guard let name = saved?.filename, !name.contains("/"), name.hasSuffix(".txt") else {
            return TranscribeModel.meetingTranscriptURL(for: movie)
        }
        return movie.deletingLastPathComponent().appendingPathComponent(name)
    }

    func forget() { defaults.removeObject(forKey: key) }

    func write(_ body: String, speakers: MeetingSpeakers, update: Bool) throws -> URL {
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
                           checksum: Data(SHA256.hash(data: data)))
        defaults.set(try JSONEncoder().encode(record), forKey: key)
        return destination
    }

    /// Library edits do not need recognition. Only rewrite the label immediately
    /// following each timestamp, even if names are swapped or spoken aloud.
    func rename(to names: MeetingSpeakers) throws -> URL {
        let original = speakers
        let text = try String(contentsOf: file, encoding: .utf8)
        let lines = try text.components(separatedBy: "\n").map { line -> String in
            if line.isEmpty { return line }
            guard let time = line.range(of: #"^\[(?:\d+:)?\d\d:\d\d\] "#, options: .regularExpression) else {
                throw RenameError()
            }
            let speech = line[time.upperBound...]
            for role in ["Call", "You"] {
                let prefix = original.label(role) + ": "
                if speech.hasPrefix(prefix) {
                    return String(line[time]) + names.label(role) + ": " + speech.dropFirst(prefix.count)
                }
            }
            throw RenameError()
        }
        return try write(lines.joined(separator: "\n"), speakers: names, update: true)
    }

    struct RenameError: LocalizedError {
        var errorDescription: String? { "Couldn’t read the speaker labels. Transcribe the original meeting again." }
    }
}

struct SpeakerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var names: MeetingSpeakers
    var save: (MeetingSpeakers) throws -> Void
    @State private var errorMessage = ""

    private var cleaned: MeetingSpeakers {
        MeetingSpeakers(you: names.you.trimmingCharacters(in: .whitespacesAndNewlines),
                        call: names.call.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Name speakers").font(.title2.bold())
            Text("These names apply only to this recording and its transcript. Everyone on the call shares one label.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, verticalSpacing: 12) {
                GridRow {
                    Label("Your microphone", systemImage: "mic")
                    TextField("You", text: $names.you)
                }
                GridRow {
                    Label("Call audio", systemImage: "speaker.wave.2")
                    TextField("Call", text: $names.call)
                }
            }
            .textFieldStyle(.roundedBorder)
            if !cleaned.valid {
                Text("Use two different names of 1–80 characters, without colons or line breaks.").font(.caption)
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
                }.keyboardShortcut(.defaultAction).disabled(!cleaned.valid)
            }
        }
        .padding(24).frame(width: 440)
    }
}
