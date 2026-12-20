import SwiftUI
import AppKit
import Combine

/// Live event log so you can see exactly what the app is doing, plus "Send log",
/// which drops the full log into Downloads (and reveals it) to attach in a message.
/// Essential when a recording fails on another machine and we can't reach its log.
struct DiagnosticsPane: View {
    @ObservedObject var model: AppModel
    @State private var log = Log.recent(400)
    @State private var exportedTo: String?
    @State private var sending = false
    @State private var sent: Bool?
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "Diagnostics",
                          subtitle: "Live event log · send it to support if a recording fails")

            HStack(spacing: 10) {
                Circle().fill(statusColor).frame(width: 10, height: 10)
                Text(statusText).font(.callout.weight(.medium))
                Spacer()
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))

            HStack(spacing: 10) {
                if Log.submitURL != nil {
                Button {
                    sending = true; sent = nil; exportedTo = nil
                    Task {
                        let ok = await Log.submit()
                        await MainActor.run { sending = false; sent = ok }
                    }
                } label: {
                    Label(sending ? "Sending…" : "Send log", systemImage: "paperplane.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(.orange).controlSize(.large)
                .disabled(sending)
                }

                Button { if let u = Log.export() { exportedTo = u.lastPathComponent; sent = nil } } label: {
                    Label("Save file", systemImage: "square.and.arrow.down")
                }.controlSize(.large)
                Button { copyLog() } label: { Label("Copy", systemImage: "doc.on.doc") }.controlSize(.large)
            }

            if sent == true {
                Label("Sent — support can read your log now. Nothing else to do.",
                      systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green)
            } else if sent == false {
                Label("Couldn't send (no internet?). Use “Save file” and send that instead.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            } else if let exportedTo {
                Label("Saved to Downloads: \(exportedTo).", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green)
            } else {
                Text(Log.submitURL != nil
                     ? "If a recording misbehaves, tap “Send log”: it uploads this log (events, build, macOS version, screen sizes — no recordings) to \(Log.submitURL?.host ?? "the developer"). Nothing is sent unless you tap it."
                     : "If a recording misbehaves, use “Save file” and attach the log to a GitHub issue. Nothing is sent automatically.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    Text(log.isEmpty ? "No events yet." : log)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                    Color.clear.frame(height: 1).id("bottom")
                }
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.07)))
                .onChange(of: log) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onReceive(tick) { _ in log = Log.recent(400) }
    }

    private var statusColor: Color {
        if model.captureStalled { return .orange }
        if model.isRecording { return .red }
        if model.isActive { return .yellow }
        return .gray
    }
    private var statusText: String {
        if model.captureStalled { return "⚠︎ Recording but NOT capturing frames — check Screen Recording permission" }
        if model.isRecording { return "Recording \(model.elapsedString)" }
        if model.isActive { return "Paused \(model.elapsedString)" }
        return "Idle · \(model.statusMessage)"
    }
    private func copyLog() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Log.recent(800), forType: .string)
    }
}
