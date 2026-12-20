import SwiftUI

/// Presenter mode: talk straight to the camera full-screen, read your script from a
/// teleprompter that never lands in the recording, and flip to your screen when you
/// want to show something. Set it up here; the on-screen bar drives it while recording.
struct PresenterPane: View {
    @ObservedObject var model: AppModel

    private var canStart: Bool { !model.selectedCameraID.isEmpty && !model.isActive && !model.isStarting && !model.isSaving }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SectionHeader(title: "Presenter",
                              subtitle: "Talk to the camera full-screen · read from a hidden teleprompter")

                if model.isActive {
                    liveCard
                }

                // Devices
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        picker("Camera", systemImage: "web.camera",
                               selection: $model.selectedCameraID, options: model.cameras,
                               empty: "No camera found")
                        picker("Microphone", systemImage: "mic",
                               selection: $model.selectedMicID, options: model.mics,
                               empty: "Default input")
                        Toggle(isOn: $model.mirrorCamera) {
                            Label("Mirror me (like a mirror)", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        }
                    }
                    .padding(6)
                }

                // Script
                VStack(alignment: .leading, spacing: 6) {
                    Label("Your script", systemImage: "text.alignleft").font(.headline)
                    Text("Paste what you'll say. It scrolls near the top of the screen while you record and is never part of the video.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $model.presenterScript)
                        .font(.system(size: 14))
                        .frame(minHeight: 150)
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.08)))
                }

                // Teleprompter settings
                GroupBox {
                    VStack(alignment: .leading, spacing: 14) {
                        slider("Text size", value: $model.teleprompterFontSize, range: 22...64,
                               caption: "\(Int(model.teleprompterFontSize)) pt")
                        slider("Scroll speed", value: $model.teleprompterSpeed, range: 0.3...2.5,
                               caption: String(format: "%.1f×", model.teleprompterSpeed))
                        Text("Start scrolling with the play button on the on-screen bar once you begin talking.")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    .padding(6)
                }

                // Start
                if !model.isActive {
                    Button {
                        model.requestStartPresenter?()
                    } label: {
                        Label("Start presenter recording", systemImage: "record.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).tint(.orange).controlSize(.large)
                    .disabled(!canStart)
                    if model.selectedCameraID.isEmpty {
                        Text("Pick a camera to start.").font(.caption).foregroundStyle(.secondary)
                    }
                }

                howItWorks
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    // Live controls (mirror of the on-screen bar).
    private var liveCard: some View {
        HStack(spacing: 12) {
            Circle().fill(.red).frame(width: 9, height: 9)
            Text(model.presenterShowingScreen ? "Recording — showing your screen" : "Recording — you're on camera")
                .font(.callout.weight(.medium))
            Spacer()
            Button { model.requestTeleprompterPlayPause?() } label: {
                Image(systemName: model.teleprompterRunning ? "pause.fill" : "play.fill")
            }.help("Play / pause the teleprompter")
            Button { model.requestTogglePresenterView?() } label: {
                Image(systemName: model.presenterShowingScreen ? "person.crop.square" : "rectangle.on.rectangle")
            }.help(model.presenterShowingScreen ? "Show me" : "Show my screen")
            Button(role: .destructive) { model.requestFinish?() } label: {
                Label("Stop", systemImage: "stop.fill")
            }.buttonStyle(.borderedProminent).tint(.red)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private var howItWorks: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("How it works", systemImage: "info.circle").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach([
                "Your camera fills the screen — talk straight to the lens.",
                "The teleprompter floats near the top for eye-line; it's never recorded.",
                "Tap the screen button on the bar to show your screen, then tap again to come back.",
                "Stop on the bar to save one full-screen video.",
            ], id: \.self) { line in
                Label(line, systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
            }
        }
        .padding(.top, 4)
    }

    // MARK: bits

    @ViewBuilder
    private func picker(_ title: String, systemImage: String, selection: Binding<String>,
                        options: [CaptureDeviceInfo], empty: String) -> some View {
        HStack {
            Label(title, systemImage: systemImage).frame(width: 130, alignment: .leading)
            Picker("", selection: selection) {
                if options.isEmpty { Text(empty).tag("") }
                ForEach(options) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
        }
    }

    @ViewBuilder
    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, caption: String) -> some View {
        HStack {
            Text(title).frame(width: 100, alignment: .leading)
            Slider(value: value, in: range)
            Text(caption).font(.caption.monospaced()).foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
        }
    }
}
