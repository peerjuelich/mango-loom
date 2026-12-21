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
                SectionHeader(title: "Record")
                if !model.isActive {
                    Picker("Recording type", selection: $model.meetingMode) {
                        Label("Screen", systemImage: "display").tag(false)
                        Label("Meeting", systemImage: "person.2").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).controlSize(.large)
                    .disabled(model.isStarting || model.isSaving)
                }

                if model.screenAccessMissing {
                    permissionWarning("Screen Recording access is off.", "Allow access and reopen Mango Loom.",
                                      action: { model.openScreenSettings?() })
                }
                if model.micAccessDenied {
                    permissionWarning("Microphone access is off.", "Allow access to record your voice.",
                                      action: { model.openMicSettings?() })
                }

                if !model.isActive && !model.isSaving {
                    VStack(alignment: .leading, spacing: 13) {
                        HStack {
                            Label("Recording area", systemImage: "rectangle.dashed")
                            Spacer()
                            if model.captureMode == .area, let region = model.captureRegion {
                                Button(region.label) { model.requestSelectArea?() }.buttonStyle(.link)
                            }
                            Picker("Recording area", selection: $model.captureMode) {
                                ForEach(CaptureMode.allCases) { Text($0.label).tag($0) }
                            }.labelsHidden().pickerStyle(.menu).fixedSize()
                        }
                        Divider()
                        HStack {
                            Label("Quality", systemImage: "sparkles.tv")
                            Spacer()
                            Picker("Quality", selection: $model.quality) {
                                ForEach(RecordingQuality.allCases) { Text($0.label).tag($0) }
                            }.labelsHidden().pickerStyle(.menu).fixedSize()
                        }
                        Divider()
                        if model.meetingMode {
                            devicePicker("Microphone", systemImage: "mic.fill", selection: Binding(get: { model.selectedMicID }, set: model.chooseMicrophone),
                                         options: model.mics, noneLabel: "System default")
                            caption("Records your mic and Mac audio separately, without a camera. After the call, a transcript is saved in Downloads. Use headphones to reduce echo.")
                        } else {
                            DisclosureGroup {
                                VStack(alignment: .leading, spacing: 10) {
                                    devicePicker("Camera", systemImage: "video.fill",
                                                 selection: Binding(get: { model.bubbleEnabled ? model.selectedCameraID : "" },
                                                                    set: model.chooseCamera),
                                                 options: model.cameras, noneLabel: "No camera")
                                    if model.cameraAccessDenied {
                                        Button("Allow camera access") { model.openCameraSettings?() }
                                    } else {
                                        Button("Rescan devices") { model.refreshDevices?() }.buttonStyle(.link)
                                    }
                                    devicePicker("Microphone", systemImage: "mic.fill", selection: Binding(get: { model.selectedMicID }, set: model.chooseMicrophone),
                                                 options: model.mics, noneLabel: "System default")
                                    Toggle("Capture system audio", isOn: $model.systemAudioEnabled)
                                }.padding(.top, 8)
                            } label: {
                                Label("Camera & audio", systemImage: "video")
                                Spacer()
                                Text(model.bubbleEnabled && !model.selectedCameraID.isEmpty ? "Camera on" : "Camera off")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(18)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
                    .disabled(model.isStarting)
                }

                if model.isActive {
                    HStack {
                        Label(model.meetingMode ? "Meeting" : "Screen", systemImage: model.meetingMode ? "person.2" : "display")
                        Spacer()
                        Text(model.areaSummary + " · " + model.quality.label).foregroundStyle(.secondary)
                        Button("Options") { model.requestOptions?() }.disabled(model.isSwitching)
                    }
                }
                if !model.isSaving {
                    Toggle(isOn: $model.notesVisible) {
                        Label("Show notes", systemImage: "note.text")
                    }.toggleStyle(.switch)
                }

                recordControls
                if !model.isActive && !model.isSaving && !model.meetingMode {
                    caption("Use the ••• menu while recording to change devices, area or camera style.")
                }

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
                } else {
                    Button { model.requestStart?() } label: {
                        Label(model.isStarting ? "Starting…" : (model.meetingMode ? "Record meeting" : "Start recording"),
                              systemImage: "record.circle.fill")
                            .fontWeight(.semibold).frame(maxWidth: .infinity).padding(.vertical, 7)
                    }
                    .buttonStyle(.borderedProminent).tint(.orange)
                    .disabled(model.isStarting || (model.meetingMode && model.micAccessDenied))
                }

            case .recording:
                HStack {
                    Button { model.requestPause?() } label: {
                        Label("Pause", systemImage: "pause.fill")
                    }.buttonStyle(.bordered)
                    Button { model.requestFinish?() } label: {
                        Label("Stop & save  \(model.elapsedString)", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }.buttonStyle(.borderedProminent).tint(.red)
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

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func devicePicker(_ title: String, systemImage: String,
                              selection: Binding<String>,
                              options: [CaptureDeviceInfo],
                              noneLabel: String) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            Picker(title, selection: selection) {
                Text(noneLabel).tag("")
                ForEach(options) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .frame(maxWidth: 240, alignment: .trailing)
        }
    }
}
