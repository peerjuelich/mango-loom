import SwiftUI
import AppKit

/// Drives the transcript panel: progress while recognizing, then the result.
@MainActor
final class TranscriptionModel: ObservableObject {
    enum Phase { case running, done, failed }
    @Published var phase: Phase = .running
    @Published var progress: Double = 0
    @Published var statusText = ""        // one-off states, e.g. a first-run model download
    @Published var transcript = ""
    @Published var errorMessage = ""
    @Published var copied = false
    @Published var availableLocales: [Locale] = []   // languages offered in the picker
    @Published var selectedLocale: Locale = .current // the spoken language to transcribe in
    let videoName: String

    var onCopy: (() -> Void)?
    var onSaveToDownloads: (() -> Void)?
    var onClose: (() -> Void)?
    var onCancel: (() -> Void)?
    var onRetranscribe: ((Locale) -> Void)?          // redo in a different language

    init(videoName: String) { self.videoName = videoName }
}

/// Floating card showing local transcription progress and the finished text.
struct TranscriptView: View {
    @ObservedObject var model: TranscriptionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "captions.bubble.fill").foregroundStyle(.orange)
                Text("Transcript").font(.headline)
                Spacer()
                Button {
                    if model.phase == .running { model.onCancel?() }
                    model.onClose?()
                } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            Text(model.videoName).font(.caption).foregroundStyle(.secondary).lineLimit(1)

            switch model.phase {
            case .running:
                VStack(alignment: .leading, spacing: 10) {
                    if model.statusText.isEmpty {
                        ProgressView(value: model.progress)
                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield.fill").foregroundStyle(.green)
                            Text("Transcribing on your Mac — \(Int(model.progress * 100))%").font(.callout)
                            Spacer()
                        }
                        Text("On-device · no internet, no cost.")
                            .font(.caption2).foregroundStyle(.tertiary)
                    } else {
                        // First-run language-model download (the only time the net is touched).
                        ProgressView()
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.blue)
                            Text(model.statusText).font(.callout)
                            Spacer()
                        }
                        Text("One-time download · afterwards it works fully offline.")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 18)

            case .failed:
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(model.errorMessage).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 10)
                languageBar

            case .done:
                ScrollView {
                    Text(model.transcript.isEmpty ? "(No speech detected.)" : model.transcript)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(height: 240)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor)))

                HStack(spacing: 8) {
                    Button { model.onCopy?(); model.copied = true } label: {
                        Label(model.copied ? "Copied" : "Copy text",
                              systemImage: model.copied ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).tint(.orange)
                    Button { model.onSaveToDownloads?() } label: {
                        Label("Save to Downloads", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

                Divider().padding(.vertical, 2)
                Text("Wrong language? Pick the spoken language and re-transcribe.")
                    .font(.caption2).foregroundStyle(.secondary)
                languageBar
            }
        }
        .padding(16)
        .frame(width: 440)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.1)))
    }

    /// Language selector + redo — the cure for wrong-language garbage output.
    private var languageBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "globe").foregroundStyle(.secondary)
            Picker("", selection: $model.selectedLocale) {
                ForEach(model.availableLocales, id: \.identifier) { loc in
                    Text(Self.languageName(loc)).tag(loc)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 170)
            Spacer()
            Button {
                model.onRetranscribe?(model.selectedLocale)
            } label: {
                Label("Re-transcribe", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(model.availableLocales.isEmpty)
        }
    }

    private static func languageName(_ l: Locale) -> String {
        Locale.current.localizedString(forIdentifier: l.identifier) ?? l.identifier
    }
}
