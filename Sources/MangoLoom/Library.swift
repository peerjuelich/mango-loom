import AppKit
import AVFoundation

/// Where recordings go. Finished files land directly in ~/Downloads (the user
/// works out of the Downloads stack); ~/Movies/Mango Loom remains the staging
/// area for in-progress segments and still lists legacy recordings.
enum RecordingsLibrary {
    /// Staging + legacy home: ~/Movies/Mango Loom/
    static var folder: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let dir = movies.appendingPathComponent("Mango Loom", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Where finished recordings are saved: ~/Downloads (same volume as staging,
    /// so the final step stays an instant move).
    static var outputFolder: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    /// Generate a poster frame + duration string for a recording (off-main safe).
    static func metadata(for url: URL) async -> (NSImage?, String?) {
        let asset = AVURLAsset(url: url)
        var thumb: NSImage?
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 640, height: 400)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        if let cg = try? await gen.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image {
            thumb = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        var durationText: String?
        let secs = (try? await asset.load(.duration))?.seconds ?? 0
        if secs.isFinite, secs > 0 {
            let t = Int(secs.rounded())
            durationText = String(format: "%d:%02d", t / 60, t % 60)
        }
        return (thumb, durationText)
    }
}

struct Recording: Identifiable, Hashable {
    let url: URL
    let date: Date
    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

@MainActor
final class LibraryModel: ObservableObject {
    @Published var recordings: [Recording] = []
    @Published var thumbnails: [URL: NSImage] = [:]
    @Published var durations: [URL: String] = [:]
    /// The recording shown in the Library preview.
    @Published var selectedURL: URL?

    @Published var meetingStatus: [URL: String] = [:]
    @Published var meetingTranscripts: [URL: URL] = [:]

    // Wired by AppDelegate.
    var onSpeakersChanged: ((URL, MeetingSpeakers) -> Void)?
    var onReveal: ((URL) -> Void)?
    var onPlay: ((URL) -> Void)?
    var onSaveToDownloads: ((URL) -> Void)?
    var onTranscribe: ((URL) -> Void)?       // transcribe any file (library or imported)
    var onImportPicker: (() -> Void)?        // open a file picker to transcribe
    var onDelete: ((URL) -> Void)?
    var onOpenFolder: (() -> Void)?
    var onOpenLibrary: (() -> Void)?

    func refresh() {
        let fm = FileManager.default
        // Finished recordings live in ~/Downloads (only our own "Mango Loom …"
        // files — never other people's movies); legacy ones stay in ~/Movies.
        let downloads = ((try? fm.contentsOfDirectory(
            at: RecordingsLibrary.outputFolder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("Mango Loom") }
        let legacy = (try? fm.contentsOfDirectory(
            at: RecordingsLibrary.folder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles])) ?? []
        recordings = (downloads + legacy)
            .filter { $0.pathExtension.lowercased() == "mov" }
            .map { url in
                let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                return Recording(url: url, date: d)
            }
            .sorted { $0.date > $1.date }
        if !recordings.contains(where: { $0.url == selectedURL }) {
            selectedURL = recordings.first?.url
        }
        // Prune caches for files deleted outside the app, or they grow forever.
        let valid = Set(recordings.map(\.url))
        meetingStatus = meetingStatus.filter { valid.contains($0.key) }
        meetingTranscripts = meetingTranscripts.filter { valid.contains($0.key) && fm.fileExists(atPath: $0.value.path) }
        for item in recordings where meetingStatus[item.url] == nil {
            let file = MeetingDocument(item.url).file
            if fm.fileExists(atPath: file.path) {
                meetingTranscripts[item.url] = file
                meetingStatus[item.url] = "Meeting transcript saved in Downloads."
            }
        }
        thumbnails = thumbnails.filter { valid.contains($0.key) }
        durations = durations.filter { valid.contains($0.key) }
        loadMetadata()
    }

    private func loadMetadata() {
        let urls = recordings.map { $0.url }
        for url in urls where thumbnails[url] == nil {
            Task.detached(priority: .utility) {
                let (img, dur) = await RecordingsLibrary.metadata(for: url)
                await MainActor.run {
                    if let img { self.thumbnails[url] = img }
                    if let dur { self.durations[url] = dur }
                }
            }
        }
    }

    func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: date)
    }
    func dateText(_ rec: Recording) -> String { dateText(rec.date) }
}
