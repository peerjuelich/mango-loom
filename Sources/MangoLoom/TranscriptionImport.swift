import CryptoKit
import Foundation

/// Voice Memos and other drag providers can revoke their URLs as soon as
/// the drop returns. Open synchronously, then copy on a background executor.
final class TranscriptionImport {
    let url: URL
    let contentID: String
    private let directory: URL

    private init(url: URL, directory: URL, contentID: String) {
        self.url = url
        self.directory = directory
        self.contentID = contentID
    }

    static func isProviderURL(_ url: URL) -> Bool {
        url.pathComponents.contains { $0.lowercased().contains("itemprovider.temporary") }
    }

    static func openIfTemporary(_ url: URL) throws -> FileHandle? {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let path = url.standardizedFileURL.path
        guard isProviderURL(url) || path.hasPrefix("/private/tmp/") || path.hasPrefix("/tmp/")
            || path.contains("/Data/tmp/") || path.hasPrefix(FileManager.default.temporaryDirectory.path + "/")
        else { return nil }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return try FileHandle(forReadingFrom: url)
    }

    static func prepare(_ handle: FileHandle, original: URL) async throws -> TranscriptionImport {
        defer { try? handle.close() }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("MangoImport-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let target = folder.appendingPathComponent(original.lastPathComponent)
            guard fm.createFile(atPath: target.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let output = try FileHandle(forWritingTo: target)
            var hash = SHA256()
            while true {
                try Task.checkCancellation()
                guard let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty else { break }
                hash.update(data: data)
                try output.write(contentsOf: data)
            }
            try output.close()
            // Repeated drops of the same recording have unrelated temporary paths.
            return TranscriptionImport(url: target, directory: folder,
                                       contentID: Data(hash.finalize()).base64EncodedString())
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}
