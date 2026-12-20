import AppKit
import UniformTypeIdentifiers

/// "Save as MP4…" for a recording: asks where (Downloads by default), exports
/// with progress, and reports the result inline. Fully local — no account,
/// no network, no time limit. The original .mov is never changed.
@MainActor
final class MP4SaveController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case exporting(Double)
        case saved(URL)
        case failed(String)
    }

    @Published private(set) var phases: [URL: Phase] = [:]
    private var tasks: [URL: Task<Void, Never>] = [:]

    var isExporting: Bool { !tasks.isEmpty }

    func phase(for recording: URL) -> Phase { phases[recording] ?? .idle }

    func saveAsMP4(_ recording: URL) {
        guard tasks[recording] == nil else { return }
        let panel = NSSavePanel()
        panel.title = "Save as MP4"
        panel.prompt = "Save"
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        panel.directoryURL = RecordingsLibrary.outputFolder
        panel.nameFieldStringValue = recording.deletingPathExtension().lastPathComponent + ".mp4"
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let dest = panel.url else { return }
            self?.export(recording, to: dest)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    func export(_ recording: URL, to dest: URL) {
        guard tasks[recording] == nil else { return }
        phases[recording] = .exporting(0)
        tasks[recording] = Task { [weak self] in
            do {
                let r = try await MP4Exporter.export(recording, to: dest, profile: .compatible) { p in
                    Task { @MainActor in
                        if case .exporting = self?.phases[recording] { self?.phases[recording] = .exporting(p) }
                    }
                }
                self?.phases[recording] = .saved(r.url)
            } catch {
                self?.phases[recording] = .failed(error.localizedDescription)
                Log.write("EXPORT failed — \(recording.lastPathComponent): \(error.localizedDescription)")
            }
            self?.tasks[recording] = nil
        }
    }

    func cancel(_ recording: URL) { tasks[recording]?.cancel() }

    func dismiss(_ recording: URL) { if tasks[recording] == nil { phases[recording] = nil } }
}
