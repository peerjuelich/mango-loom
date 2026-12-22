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
            guard score >= 0.42 else { throw ProfileError.conflictingName }
            if score < 0.98 {
                profiles[i].references = Array((profiles[i].references + [voice.vector]).suffix(4))
            }
        } else {
            profiles.append(Profile(name: name, references: [voice.vector]))
        }
    }

    func match(_ voice: VoicePrint) -> String? {
        guard voice.usable else { return nil }
        let scores = profiles.map { profile in
            (name: profile.name, score: profile.references.map { Self.similarity($0, voice.vector) }.max() ?? -1)
        }.sorted { $0.score > $1.score }
        // Require both a strong similarity and a clear lead over other people.
        guard let top = scores.first, top.score >= 0.68,
              top.score - (scores.dropFirst().first?.score ?? -1) >= 0.10 else { return nil }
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
    static let shared = VoiceProfileStore()
    @Published private(set) var profiles = VoiceProfiles()
    @Published private(set) var unavailable = false
    private let keychain: VoiceKeychain

    init(keychain: VoiceKeychain = VoiceKeychain()) {
        self.keychain = keychain
        reload()
    }

    func reload() {
        do {
            profiles = try keychain.load()
            unavailable = false
        } catch {
            unavailable = true
            profiles = VoiceProfiles()
        }
    }

    func update(_ change: (inout VoiceProfiles) throws -> Void) throws {
        var next = try keychain.load()
        try change(&next)
        try keychain.save(next)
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
