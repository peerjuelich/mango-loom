import SwiftUI

private let panelWidth: CGFloat = 380

/// The settings card shown as a popup anchored to the camera bubble.
struct SettingsPopupView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        ControlPanelView(model: model)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10))
            )
    }
}

/// The main control window contents. When `embedded` is true it fills a
/// resizable pane inside the main app window (no fixed 380-pt width, no
/// hide-to-Dock button, no version footer — those live in the window chrome
/// and the Settings pane instead).
struct ControlPanelView: View {
    @ObservedObject var model: AppModel
    var embedded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header

                section("Mode") {
                    Toggle(isOn: $model.meetingMode) {
                        Label("Meeting mode", systemImage: "person.2.fill")
                    }
                    .disabled(model.isActive)
                    caption("Records the meeting — screen + system audio + your mic, no camera bubble.")
                }

                if model.screenAccessMissing {
                    permissionWarning("Screen Recording is off for Mango Loom.",
                                      "Nothing can be recorded until you allow it. After turning it on, quit and reopen Mango Loom.",
                                      action: { model.openScreenSettings?() })
                }
                if model.micAccessDenied {
                    permissionWarning("Microphone access is off.",
                                      "Recordings will have no voice (system audio still works).",
                                      action: { model.openMicSettings?() })
                }
                section("Sources") {
                    devicePicker("Camera", systemImage: "video.fill",
                                 selection: $model.selectedCameraID,
                                 options: model.cameras, noneLabel: "No camera")
                    if model.cameraAccessDenied {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Camera access is off for Mango Loom.").font(.caption)
                                Text("macOS hides all cameras (incl. your iPhone) until you allow it.")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Open Settings") { model.openCameraSettings?() }
                                .controlSize(.small)
                        }
                    } else {
                        HStack(spacing: 6) {
                            Text("iPhone (Continuity) not listed?").font(.caption2).foregroundStyle(.tertiary)
                            Button("Rescan") { model.refreshDevices?() }
                                .buttonStyle(.link).font(.caption2)
                            Spacer()
                        }
                    }
                    devicePicker("Microphone", systemImage: "mic.fill",
                                 selection: $model.selectedMicID,
                                 options: model.mics, noneLabel: "Default")
                    Toggle(isOn: $model.systemAudioEnabled) {
                        Label("Capture system audio", systemImage: "speaker.wave.2.fill")
                    }
                }

                section("Recording area") {
                    Picker("", selection: $model.captureMode) {
                        ForEach(CaptureMode.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)

                    HStack(spacing: 8) {
                        Image(systemName: model.captureMode == .fullScreen
                              ? "rectangle.dashed" : "rectangle.dashed.badge.record")
                            .foregroundStyle(.secondary)
                        Text(model.areaSummary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if model.captureMode == .area {
                            Button("Select…") { model.requestSelectArea?() }
                                .controlSize(.small)
                        }
                    }
                }

                section("Quality") {
                    Picker("", selection: $model.quality) {
                        ForEach(RecordingQuality.allCases) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .disabled(model.isActive)
                    caption(model.quality.detail)
                }

                section("Camera bubble") {
                    if model.meetingMode {
                        caption("Off in meeting mode.")
                    }
                    Toggle(isOn: $model.bubbleEnabled) {
                        Label("Show camera bubble", systemImage: "circle.dashed")
                    }
                    .disabled(model.meetingMode || model.isActive)
                    if model.bubbleEnabled {
                        segmentedRow("Size", selection: $model.bubbleSize,
                                     items: BubbleSize.allCases) { $0.label }
                        segmentedRow("Shape", selection: $model.bubbleShape,
                                     items: BubbleShape.allCases) { $0.label }
                        menuRow("Corner", selection: $model.bubbleCorner,
                                items: BubbleCorner.allCases) { $0.label }
                        Toggle(isOn: $model.mirrorCamera) {
                            Label("Mirror me", systemImage: "person.fill.and.arrow.left.and.arrow.right")
                        }
                        Toggle(isOn: $model.editableMode) {
                            Label("Edit later (move circle after)", systemImage: "slider.horizontal.below.rectangle")
                        }
                        .disabled(model.isActive)
                        caption(model.editableMode
                                ? "Records a clean screen + separate camera, then opens an editor to position the circle. Single take (no pause)."
                                : "Tip: drag the bubble anywhere on screen.")
                    }
                }

                section("Notes") {
                    Toggle(isOn: $model.notesVisible) {
                        Label("Show notes overlay", systemImage: "note.text")
                    }
                    caption("Visible to you, hidden from the recording.")
                }

                recordControls

                if !embedded {
                    HStack(spacing: 6) {
                        Text("Version \(appVersion)")
                            .font(.caption2).foregroundStyle(.tertiary)
                        Spacer()
                        Button("Check for Updates") { model.checkForUpdates?() }
                            .buttonStyle(.link).font(.caption2)
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: embedded ? 640 : panelWidth, alignment: .leading)
        }
        .frame(maxWidth: embedded ? .infinity : panelWidth)
    }

    private var appVersion: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(v) (\(b))"
    }

    // MARK: Pieces

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "record.circle.fill")
                .font(.system(size: 26))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Mango Loom").font(.title2.bold())
                Text("Screen + camera recorder").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !embedded {
                Button { model.requestHide?() } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.yellow)
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)
                .help("Hide to the Dock")
            }
        }
    }

    @ViewBuilder
    private var recordControls: some View {
        VStack(spacing: 10) {
            switch model.phase {
            case .idle:
                if model.isSaving {
                    if let progress = model.cameraProgress {
                        ProgressView("Adding camera to recording…", value: progress)
                    } else {
                        ProgressView("Saving recording…")
                    }
                } else if model.armed {
                    Text("Drag the camera into place, then press ● on it to record — or Start below.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button { model.requestStart?() } label: {
                        Label(model.isStarting ? "Starting…" : "Start recording",
                              systemImage: "record.circle.fill")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(model.isStarting)
                    Button("Cancel") { model.requestCancelArm?() }
                        .buttonStyle(.bordered).frame(maxWidth: .infinity)
                } else {
                    Button { model.requestArm?() } label: {
                        Label("Start recording", systemImage: "record.circle")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent).tint(.orange)
                    .disabled(model.isStarting)
                }

            case .recording:
                if model.isEditableSession {
                    Text("Recording  \(model.elapsedString)")
                        .font(.caption).foregroundStyle(.secondary)
                    Button { model.requestFinish?() } label: {
                        Label("Stop & Edit", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent).tint(.red)
                } else {
                    Text("Recording clip \(model.clipCount + 1)")
                        .font(.caption).foregroundStyle(.secondary)
                    Button { model.requestPause?() } label: {
                        Label("Pause clip  \(model.elapsedString)", systemImage: "pause.fill")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent).tint(.red)
                    Button { model.requestFinish?() } label: {
                        Label("Finish & Save", systemImage: "checkmark.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

            case .paused:
                Text("\(model.clipCount) clip\(model.clipCount == 1 ? "" : "s") recorded · \(model.elapsedString)")
                    .font(.caption).foregroundStyle(.secondary)
                Button { model.requestResume?() } label: {
                    Label("Continue — record clip \(model.clipCount + 1)", systemImage: "play.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent).tint(.orange)
                HStack(spacing: 8) {
                    Button { model.requestRetake?() } label: {
                        Label("Retake clip", systemImage: "arrow.counterclockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Button { model.requestFinish?() } label: {
                        Label("Finish & Save", systemImage: "checkmark.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).tint(.green)
                }
            }

            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 8, height: 8)
                Text(model.statusMessage)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer()
                if model.phase == .paused {
                    Button("Discard all") { model.requestDiscardAll?() }
                        .buttonStyle(.link).font(.caption).foregroundStyle(.red)
                } else {
                    Button { model.openLibrary?() } label: {
                        Label("Recordings", systemImage: "play.rectangle.on.rectangle")
                    }
                    .buttonStyle(.link).font(.caption)
                }
            }
        }
        .controlSize(.large)
        .padding(.top, 2)
    }

    private var statusColor: Color {
        switch model.phase {
        case .idle:      return .secondary
        case .recording: return .red
        case .paused:    return .yellow
        }
    }

    // MARK: Reusable bits

    @ViewBuilder
    /// A permission problem the user must fix in System Settings, with a button
    /// that opens the right pane.
    private func permissionWarning(_ title: String, _ detail: String, action: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption.bold())
                Text(detail).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Open Settings", action: action).controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.12)))
    }

    private func section<Content: View>(_ title: String,
                                        @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.caption.bold()).foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12)
            .fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func devicePicker(_ title: String, systemImage: String,
                              selection: Binding<String>,
                              options: [CaptureDeviceInfo],
                              noneLabel: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: systemImage).font(.subheadline)
            Picker(title, selection: selection) {
                Text(noneLabel).tag("")
                ForEach(options) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)
        }
    }

    private func segmentedRow<T: Hashable & Identifiable>(
        _ title: String, selection: Binding<T>, items: [T],
        label: @escaping (T) -> String) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.subheadline).frame(width: 52, alignment: .leading)
            Picker(title, selection: selection) {
                ForEach(items) { Text(label($0)).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented)
        }
    }

    private func menuRow<T: Hashable & Identifiable>(
        _ title: String, selection: Binding<T>, items: [T],
        label: @escaping (T) -> String) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.subheadline).frame(width: 52, alignment: .leading)
            Picker(title, selection: selection) {
                ForEach(items) { Text(label($0)).tag($0) }
            }
            .labelsHidden().pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
