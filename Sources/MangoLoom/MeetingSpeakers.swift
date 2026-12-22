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
        return names.allSatisfy {
            !$0.isEmpty && $0.count <= 80 && !$0.contains(":") && !$0.contains(where: \.isNewline)
        }
    }
}

/// Keep transcript labels, timings and line-to-role mapping in local preferences.
/// Imported memos use Downloads. Never overwrite a user-edited copy.
@MainActor
struct MeetingDocument {
    private struct Saved: Codable {
        let speakers: MeetingSpeakers
        let filename: String
        let checksum: Data
        let samples: [VoiceSample]?
        let lineRoles: [String]?
        let inDownloads: Bool?
    }

    let movie: URL
    private let defaults: UserDefaults
    private let key: String

    private let downloads: URL
    private let temporary: Bool

    init(_ movie: URL, defaults: UserDefaults = .standard, importID: String? = nil,
         downloads: URL = RecordingsLibrary.outputFolder) {
        self.downloads = downloads
        self.temporary = importID != nil || TranscriptionImport.isProviderURL(movie)
        self.movie = movie
        self.defaults = defaults
        if let importID {
            key = "meeting.import." + importID
            return
        }
        let values = try? movie.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
        let identity = "\(movie.standardizedFileURL.path)|\(values?.creationDate?.timeIntervalSince1970 ?? 0)|\(values?.fileSize ?? 0)"
        key = "meeting." + Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
    }

    private var saved: Saved? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: data)
    }

    var speakers: MeetingSpeakers { saved?.speakers ?? MeetingSpeakers() }

    /// Explicit per-recording choices always win over future profile matches.
    func resolvedNames(for voices: [String: VoicePrint], profiles: VoiceProfiles? = nil) -> MeetingSpeakers {
        if let saved { return saved.speakers }
        guard !voices.isEmpty, (defaults.object(forKey: "matchVoiceProfiles") as? Bool) != false else {
            return MeetingSpeakers()
        }
        let local = profiles ?? VoiceProfileStore.shared.profiles
        var names = MeetingSpeakers()
        for (role, voice) in voices {
            if let name = local.match(voice) { names.set(role, to: name) }
        }
        return names
    }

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

    private var preferredFile: URL {
        let directory = temporary ? downloads : movie.deletingLastPathComponent()
        return directory.appendingPathComponent(TranscribeModel.meetingTranscriptURL(for: movie).lastPathComponent)
    }

    var file: URL {
        guard let record = saved, !record.filename.contains("/"), record.filename.hasSuffix(".txt") else {
            return preferredFile
        }
        let directory = (temporary || record.inDownloads == true) ? downloads : movie.deletingLastPathComponent()
        return directory.appendingPathComponent(record.filename)
    }

    private func persist(_ data: Data, update: Bool) throws -> URL {
        let existing = saved
        let previous = file
        let base = existing?.inDownloads == true ? downloads.appendingPathComponent(preferredFile.lastPathComponent) : preferredFile
        do {
            if update, let existing, let old = try? Data(contentsOf: previous),
               Data(SHA256.hash(data: old)) == existing.checksum {
                try data.write(to: previous, options: .atomic)
                return previous
            }
            let target = RecordingController.unusedURL(base)
            try data.write(to: target, options: .withoutOverwriting)
            return target
        } catch let error as CocoaError where [.fileWriteNoPermission, .fileWriteVolumeReadOnly,
                                                .fileNoSuchFile, .fileReadNoPermission].contains(error.code) {
            // Also handle normal files on read-only media and folders that
            // disappear between transcription and the speaker edit.
            let fallback = downloads.appendingPathComponent(base.lastPathComponent)
            guard fallback.standardizedFileURL != base.standardizedFileURL else { throw error }
            let target = RecordingController.unusedURL(fallback)
            try data.write(to: target, options: .withoutOverwriting)
            return target
        }
    }

    func forget() { defaults.removeObject(forKey: key) }

    func write(_ body: String, speakers: MeetingSpeakers, update: Bool, samples: [VoiceSample], lineRoles: [String]) throws -> URL {
        let data = Data(body.utf8)
        let destination = try persist(data, update: update)
        let record = Saved(speakers: speakers, filename: destination.lastPathComponent,
                           checksum: Data(SHA256.hash(data: data)), samples: samples, lineRoles: lineRoles,
                           inDownloads: destination.deletingLastPathComponent().standardizedFileURL.path == downloads.standardizedFileURL.path)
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
        // Two voices may share a display name but must stay independently editable.
        let record = saved
        let known = record?.checksum == Data(SHA256.hash(data: Data(text.utf8))) ? record?.lineRoles : nil
        var mapping: [String] = []
        let lines = try text.components(separatedBy: "\n").map { line -> String in
            if line.isEmpty { return line }
            guard let time = line.range(of: #"^\[(?:\d+:)?\d\d:\d\d\] "#, options: .regularExpression) else {
                throw RenameError()
            }
            let speech = line[time.upperBound...]
            let candidates = roles.filter { speech.hasPrefix(original.label($0) + ": ") }
            let role: String
            if let known, mapping.count < known.count, candidates.contains(known[mapping.count]) {
                role = known[mapping.count]
            } else if candidates.count == 1, let only = candidates.first {
                role = only
            } else {
                // An outside edit invalidates the stored role order. Don't guess.
                throw RenameError()
            }
            mapping.append(role)
            let prefix = original.label(role) + ": "
            return String(line[time]) + names.label(role) + ": " + speech.dropFirst(prefix.count)
        }
        return try write(lines.joined(separator: "\n"), speakers: names, update: true, samples: clips, lineRoles: mapping)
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
    var voices: [String: VoicePrint] = [:]
    var save: (MeetingSpeakers) throws -> Void
    @ObservedObject private var store = VoiceProfileStore.shared
    @AppStorage("matchVoiceProfiles") private var matching = true
    @State private var selected: Set<String> = []
    @State private var review: [String: VoiceProfiles.Outcome] = [:]
    @State private var saving = false
    @State private var saveTask: Task<Void, Never>?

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

    private var offersProfiles: Bool {
        !voices.isEmpty || (movie != nil && !samples.isEmpty && VoiceDetector.bundled != nil)
    }

    private func eligible(_ role: String) -> Bool {
        if let voice = voices[role] { return voice.usable }
        return voices.isEmpty && movie != nil && samples.contains { $0.role == role && $0.duration >= 2 }
    }

    private var canSave: Bool {
        cleaned.valid(for: roles) && selected.allSatisfy { !roles.contains(cleaned.label($0)) }
    }

    @ViewBuilder
    private func profileControl(_ role: String) -> some View {
        let available = eligible(role)
        HStack(spacing: 8) {
            if !store.profiles.names.isEmpty {
                Menu {
                    ForEach(store.profiles.names, id: \.self) { name in
                        Button(name) { names.set(role, to: name) }
                    }
                } label: { Image(systemName: "person.crop.circle") }
                .menuStyle(.borderlessButton).fixedSize().help("Choose a saved name")
            }
            let matched = matching && voices[role].flatMap(store.profiles.match) == cleaned.label(role)
            if matched {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    .help("Matched a saved voice. Edit the name to correct this recording.")
            }
            Toggle(matched ? "Add sample" : "Remember", isOn: Binding(get: { selected.contains(role) }, set: { on in
                if on { selected.insert(role) } else { selected.remove(role) }
            }))
            .toggleStyle(.checkbox)
            .disabled(!available)
            .help(available ? "Save this voice for future recordings" : "Needs at least two seconds of clear speech")
        }
    }

    private func commit() {
        let labels = cleaned
        let requested = selected
        preview.stop()
        errorMessage = ""
        saving = true
        saveTask = Task { @MainActor in
            defer { saving = false }
            var enrollment: [VoiceProfiles.Request] = []
            var savedNames = false
            do {
                try Task.checkCancellation()
                try save(labels)
                savedNames = true
                for role in roles where requested.contains(role) {
                    try Task.checkCancellation()
                    var voice = voices[role]
                    if voice == nil, let movie, let sample = samples.first(where: { $0.role == role }) {
                        voice = try? await Transcriber().voiceForEnrollment(sample, movie: movie)
                    }
                    enrollment.append(.init(role: role, name: labels.label(role), voice: voice))
                }
                try Task.checkCancellation()
                if !enrollment.isEmpty {
                    var outcomes: [String: VoiceProfiles.Outcome] = [:]
                    try store.update { profiles in outcomes = profiles.enroll(enrollment) }
                    selected = []
                    if outcomes.values.contains(where: \.skipped) {
                        review = outcomes
                        return
                    }
                }
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = (savedNames ? "Names saved for this recording. Profiles unchanged. " : "") + error.localizedDescription
            }
        }
    }

    var body: some View {
        Group {
            if review.isEmpty {
                editor
            } else {
                VoiceSaveReview(roles: roles, names: cleaned, outcomes: review,
                                movie: movie, samples: samples, edit: { review = [:] })
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .padding(24).frame(width: offersProfiles ? 625 : 490)
        .onDisappear { preview.stop(); saveTask?.cancel() }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Name speakers").font(.title2.bold())
            Text("Play a sample to check each voice. Give split rows the same name if they belong to one person.")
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
                                .frame(minWidth: 140)
                            if offersProfiles { profileControl(role) }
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
            if offersProfiles {
                Label("Remember saves a voice profile in this Mac’s Keychain for future recordings. Only save voices with permission.",
                      systemImage: "lock.fill")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if roles.contains(where: { !eligible($0) }) {
                    Text("Short or unclear voices can be named for this recording only.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !cleaned.valid(for: roles) {
                Text("Use 1–80 characters per name, without colons or line breaks.").font(.caption)
            } else if !canSave {
                Text("Enter a name for every voice you want to remember.").font(.caption)
            }
            if !errorMessage.isEmpty {
                Text(errorMessage).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Reset names") { names = MeetingSpeakers(); selected = [] }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save", action: commit)
                    .keyboardShortcut(.defaultAction).disabled(!canSave)
            }
        }
    }
}

/// Report only after the transcript and any compatible profiles have been
/// committed. Closing this view never writes the transcript a second time.
struct VoiceSaveReview: View {
    @Environment(\.dismiss) private var dismiss
    let roles: [String]
    let names: MeetingSpeakers
    let outcomes: [String: VoiceProfiles.Outcome]
    let movie: URL?
    let samples: [VoiceSample]
    let edit: () -> Void
    @StateObject private var preview = VoicePreview()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Speaker names saved", systemImage: "checkmark.circle.fill")
                .font(.title2.bold()).foregroundStyle(.primary, .green)
            Text("All names apply to this recording. Skipped samples won’t change future matches.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(roles, id: \.self) { role in
                        if let outcome = outcomes[role] {
                            HStack(spacing: 12) {
                                if let movie, let sample = samples.first(where: { $0.role == role }) {
                                    ListenButton(preview: preview, sample: sample, url: movie, example: true)
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(role) · \(names.label(role))").fontWeight(.medium)
                                    Label(outcome.rawValue, systemImage: outcome.skipped
                                          ? "exclamationmark.triangle" : "checkmark.circle")
                                        .foregroundStyle(outcome.skipped ? Color.orange : Color.green)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                            }
                        }
                    }
                }.padding(4)
            }.frame(height: min(300, CGFloat(outcomes.count * 68)))
            if preview.failed { Text("Couldn’t play this sample.").foregroundStyle(.red) }
            HStack {
                Button("Edit speakers") { preview.stop(); edit() }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .onDisappear { preview.stop() }
    }
}
