import CommonCrypto
import Foundation

/// Temporary input for one share. Neither the password nor its derived key
/// belongs in the URL, clipboard, preferences or retry files.
struct ShareAccess: Sendable {
    let password: String
    let ttlSeconds: Int

    var valid: Bool {
        password.trimmingCharacters(in: .whitespacesAndNewlines).count >= 12
            && password.utf16.count <= 256 && !password.contains(where: { $0.isNewline })
            && ttlSeconds > 0
    }

    /// The browser uses the same Web Crypto parameters with the per-upload UUID.
    func proof(for clientRef: String) async throws -> String {
        guard valid else { throw ShareError.invalidAccess }
        return try await Task.detached(priority: .userInitiated) {
            let utf8 = password.precomposedStringWithCanonicalMapping.utf8CString
            let salt = Array("MangoLoom/v2/\(clientRef)".utf8)
            var key = [UInt8](repeating: 0, count: 32)
            let result = utf8.withUnsafeBufferPointer { input in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), input.baseAddress, input.count - 1,
                                      salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                      600_000, &key, 32)
            }
            guard result == kCCSuccess else { throw ShareError.invalidAccess }
            return key.map { String(format: "%02x", $0) }.joined()
        }.value
    }
}
