import SwiftUI

enum IncidentReport {
    enum Failure: LocalizedError {
        case empty
        var errorDescription: String? { "No logged events in this time range. Try a wider range." }
    }

    static func events(in log: String, from start: Date, through end: Date) -> [String] {
        let stamp = ISO8601DateFormatter()
        return log.split(separator: "\n").compactMap { line in
            guard let date = stamp.date(from: String(line.prefix(20))), date >= start, date <= end else { return nil }
            return String(line)
        }
    }

    static func save(from start: Date, through end: Date, log: URL = Log.url,
                     folder: URL = RecordingsLibrary.outputFolder) throws -> URL {
        let lines = events(in: try String(contentsOf: log, encoding: .utf8), from: start, through: end)
        guard !lines.isEmpty else { throw Failure.empty }
        let destination = RecordingController.unusedURL(folder.appendingPathComponent(
            "Mango Loom report \(Int(start.timeIntervalSince1970)).txt"))
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: destination, options: .withoutOverwriting)
        return destination
    }
}

struct DiagnosticsPane: View {
    @Environment(\.dismiss) private var dismiss
    @State private var start = Date().addingTimeInterval(-900)
    @State private var end = Date()
    @State private var errorText = ""
    @State private var saving = false
    @State private var saved: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionHeader(title: "Report an incident", subtitle: "Choose the time of the incident in your local time zone.")
            DatePicker("From", selection: $start).disabled(saving)
            DatePicker("Through", selection: $end).disabled(saving)
            Text("Only log entries from these minutes are saved in Downloads. They may include filenames and device names. Nothing is uploaded.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !errorText.isEmpty { Text(errorText).foregroundStyle(.orange) }
            if let saved {
                Button("Show saved report in Finder") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
            }
            HStack {
                Button(saved == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(saving ? "Saving…" : "Save report") {
                    let from = Calendar.current.dateInterval(of: .minute, for: start)?.start ?? start
                    let to = (Calendar.current.dateInterval(of: .minute, for: end)?.end ?? end).addingTimeInterval(-0.001)
                    errorText = ""
                    saving = true
                    Task {
                        defer { saving = false }
                        do { saved = try await Task.detached { try IncidentReport.save(from: from, through: to) }.value }
                        catch { errorText = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction).disabled(saving || Calendar.current.compare(start, to: end, toGranularity: .minute) == .orderedDescending || saved != nil)
            }
        }
        .onChange(of: start) { _, _ in saved = nil }
        .onChange(of: end) { _, _ in saved = nil }
        .padding(24).frame(width: 460)
    }
}
