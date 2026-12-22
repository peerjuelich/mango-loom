import Foundation
import Security
import SwiftUI

/// Enrollment is explicit. Neither recognition nor a manual name correction
/// updates a reference vector. Names are local to this Mac's login keychain.
struct VoiceProfiles: Codable {
    private struct Profile: Codable {
        var name: String
        var references: [[Float]]
    }
    private var profiles: [Profile] = []
    var names: [String] { profiles.map(\.name).sorted() }

    func sampleCount(for name: String) -> Int {
        profiles.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.references.count ?? 0
    }

    enum ProfileError: LocalizedError {
        case unclear, keychain, conflictingName
        var errorDescription: String? {
            switch self {
            case .unclear: return "This voice needs more clear speech. Uncheck Remember to save just the name."
            case .keychain: return "Couldn’t access voice profiles. Check your login keychain and try again."
            case .conflictingName: return "That name belongs to a different sounding voice. Use a different name or forget the old profile in Settings."
            }
        }
    }

    private static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return -1 }
        return zip(a, b).reduce(Float.zero) { $0 + $1.0 * $1.1 }
    }

    mutating func remember(_ voice: VoicePrint, as name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard voice.usable, !name.isEmpty, name.count <= 80, !name.contains(":"),
              !name.contains(where: \.isNewline) else { throw ProfileError.unclear }
        if let i = profiles.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            let score = profiles[i].references.map { Self.similarity($0, voice.vector) }.max() ?? -1
            guard score >= 0.64 else { throw ProfileError.conflictingName }
            if score < 0.98 {
                profiles[i].references = Array((profiles[i].references + [voice.vector]).suffix(4))
            }
        } else {
            profiles.append(Profile(name: name, references: [voice.vector]))
        }
    }

    func match(_ voice: VoicePrint) -> String? {
        guard voice.usable else { return nil }
        let scores = profiles.compactMap { profile -> (name: String, best: Float, agrees: Bool)? in
            let ranked = profile.references.map { Self.similarity($0, voice.vector) }.sorted(by: >)
            guard let best = ranked.first else { return nil }
            // A lone example must clear a higher threshold. Once two or more
            // are saved, a single close example can no longer decide a match.
            let agrees = ranked.count == 1 ? best >= 0.72 : ranked[1] >= 0.68
            return (profile.name, best, agrees)
        }.sorted { $0.best > $1.best }
        // Even a rival with inconsistent references can veto an ambiguous match.
        guard let top = scores.first, top.agrees,
              top.best - (scores.dropFirst().first?.best ?? -1) >= 0.12 else { return nil }
        return top.name
    }

    mutating func forget(_ name: String) { profiles.removeAll { $0.name == name } }
}

struct VoiceKeychain {
    var service = "com.mangoloom.recorder.voice-profiles.v1"
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrAccount as String: "speaker-model-1",
         kSecAttrService as String: service,
         kSecAttrSynchronizable as String: false]
    }

    func load() throws -> VoiceProfiles {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return VoiceProfiles() }
        guard status == errSecSuccess, let data = result as? Data,
              let profiles = try? PropertyListDecoder().decode(VoiceProfiles.self, from: data)
        else { throw VoiceProfiles.ProfileError.keychain }
        return profiles
    }

    func save(_ profiles: VoiceProfiles) throws {
        if profiles.names.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw VoiceProfiles.ProfileError.keychain }
            return
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(profiles)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "Mango Loom voice profiles"
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw VoiceProfiles.ProfileError.keychain }
    }
}

@MainActor
final class VoiceProfileStore: ObservableObject {
    // Only the packaged app should open the user's voice profiles. Standalone
    // test runners and previews keep their synthetic profiles in memory.
    static let shared = VoiceProfileStore(keychain:
        Bundle.main.bundleIdentifier == "com.mangoloom.recorder" ? VoiceKeychain() : nil)
    @Published private(set) var profiles = VoiceProfiles()
    @Published private(set) var unavailable = false
    private let keychain: VoiceKeychain?

    init(keychain: VoiceKeychain?) {
        self.keychain = keychain
        reload()
    }

    func reload() {
        guard let keychain else { return }
        do {
            profiles = try keychain.load()
            unavailable = false
        } catch {
            unavailable = true
            profiles = VoiceProfiles()
        }
    }

    func update(_ change: (inout VoiceProfiles) throws -> Void) throws {
        var next = try keychain?.load() ?? profiles
        try change(&next)
        try keychain?.save(next)
        profiles = next
        unavailable = false
    }
}

struct VoiceProfileSettings: View {
    @ObservedObject var store = VoiceProfileStore.shared
    @AppStorage("matchVoiceProfiles") private var enabled = true
    @State private var deleting: String?
    @State private var errorMessage = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Automatically name matching voices", isOn: $enabled)
            Text("Use Remember in Name speakers to save a voice on this Mac. Forgetting a profile leaves existing transcripts unchanged.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if store.unavailable {
                Button("Retry Keychain access") { store.reload() }
            } else if store.profiles.names.isEmpty {
                Text("No saved voices").foregroundStyle(.secondary)
            }
            ForEach(store.profiles.names, id: \.self) { name in
                HStack {
                    Text(name)
                    let count = store.profiles.sampleCount(for: name)
                    Text(count == 1 ? "1 sample" : "\(count) samples").foregroundStyle(.secondary)
                    Spacer()
                    Button("Forget…") { deleting = name }
                }
            }
            if !errorMessage.isEmpty { Text(errorMessage).foregroundStyle(.red) }
        }
        .alert("Forget \(deleting ?? "")’s voice?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting
        ) { name in
            Button("Forget", role: .destructive) {
                do { try store.update { $0.forget(name) }; errorMessage = "" }
                catch { errorMessage = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}
