import AppKit
import SwiftUI

/// Floating teleprompter / notes panel. Because it belongs to our application,
/// it is automatically excluded from the screen recording (the capture filter
/// excludes our whole app and only makes an exception for the camera bubble).
final class NotesWindow: NSPanel {
    init(model: AppModel) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 420),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        title = "Notes — hidden from recording"
        isFloatingPanel = true
        // Same tier as the other overlays so notes stay readable over another
        // app's full-screen space (a plain .floating panel disappears there).
        level = .screenSaver
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        collectionBehavior = .recordingOverlay
        isReleasedWhenClosed = false

        let hosting = NSHostingView(rootView: NotesView(model: model))
        contentView = hosting

        self.model = model
        delegate = self
    }

    private weak var model: AppModel?

    func showBelowCamera() {
        if let screen = NSScreen.screens.first(where: { $0.displayID == CGMainDisplayID() }) ?? NSScreen.main {
            let v = screen.visibleFrame
            setFrameTopLeftPoint(NSPoint(x: v.midX - frame.width / 2, y: v.maxY - 6))
        }
        orderFrontRegardless()
    }

    override var canBecomeKey: Bool { true }
}

extension NotesWindow: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        model?.notesVisible = false
    }
}

private struct NotesView: View {
    @ObservedObject var model: AppModel
    @State private var editing: Bool

    init(model: AppModel) {
        self.model = model
        // Start in edit mode only when there's nothing to read yet.
        _editing = State(initialValue: model.notesText.isEmpty)
    }

    /// Render the notes as Markdown (so `**bold**`, `*italic*`, etc. format
    /// automatically), preserving line breaks. Falls back to plain text.
    private var rendered: AttributedString {
        (try? AttributedString(
            markdown: model.notesText,
            options: .init(allowsExtendedAttributes: true,
                           interpretedSyntax: .inlineOnlyPreservingWhitespace,
                           failurePolicy: .returnPartiallyParsedIfPossible)))
            ?? AttributedString(model.notesText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "eye.slash.fill")
                    .foregroundStyle(.secondary)
                Text("Hidden from the recording")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    editing.toggle()
                } label: {
                    Label(editing ? "Done" : "Edit",
                          systemImage: editing ? "checkmark" : "pencil")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if editing {
                TextEditor(text: $model.notesText)
                    .font(.system(size: 15, weight: .regular, design: .rounded))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color(nsColor: .textBackgroundColor).opacity(0.6))
                    )
            } else if model.notesText.isEmpty {
                VStack {
                    Spacer()
                    Text("Tap **Edit** to add your script.\nSupports **bold**, *italic* and line breaks.")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    Text(rendered)
                        .font(.system(size: 16, weight: .regular, design: .rounded))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(nsColor: .textBackgroundColor).opacity(0.4))
                )
            }
        }
        .padding(12)
        .frame(minWidth: 300, minHeight: 260)
    }
}
