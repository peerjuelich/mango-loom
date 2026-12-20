import SwiftUI
import AppKit

// MARK: - Navigation

enum AppSection: String, CaseIterable, Identifiable {
    case record, presenter, library, sharedLinks, transcribe, projects, diagnostics, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .record:      return "Record"
        case .presenter:   return "Presenter"
        case .library:     return "Library"
        case .sharedLinks: return "Shared Links"
        case .transcribe:  return "Transcribe"
        case .projects:    return "Projects"
        case .diagnostics: return "Diagnostics"
        case .settings:    return "Settings"
        }
    }
    var icon: String {
        switch self {
        case .record:      return "record.circle"
        case .presenter:   return "person.crop.rectangle"
        case .library:     return "play.rectangle.on.rectangle"
        case .sharedLinks: return "link"
        case .transcribe:  return "captions.bubble"
        case .projects:    return "slider.horizontal.below.rectangle"
        case .diagnostics: return "doc.text.magnifyingglass"
        case .settings:    return "gearshape"
        }
    }
}

@MainActor
final class NavModel: ObservableObject {
    @Published var selection: AppSection? = .record
}

// MARK: - Root (sidebar + detail)

struct RootView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var library: LibraryModel
    @ObservedObject var transcribe: TranscribeModel
    @ObservedObject var nav: NavModel
    @ObservedObject var saver: MP4SaveController
    @ObservedObject var share: ShareCoordinator

    var body: some View {
        NavigationSplitView {
            List(selection: $nav.selection) {
                ForEach(AppSection.allCases) { s in
                    Label(s.title, systemImage: s.icon).tag(s)
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 200, max: 240)
            .safeAreaInset(edge: .top, spacing: 0) { brand }
            .safeAreaInset(edge: .bottom, spacing: 0) { recordingBadge }
        } detail: {
            detail
                .frame(minWidth: 560, minHeight: 480)
        }
    }

    private var brand: some View {
        HStack(spacing: 8) {
            Image(systemName: "record.circle.fill")
                .font(.system(size: 18)).foregroundStyle(.orange)
            Text("Mango Loom").font(.headline)
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    /// A live recording indicator pinned to the bottom of the sidebar.
    @ViewBuilder
    private var recordingBadge: some View {
        if model.isActive {
            HStack(spacing: 6) {
                Circle().fill(model.isRecording ? .red : .yellow).frame(width: 8, height: 8)
                Text(model.isRecording ? "Recording \(model.elapsedString)" : "Paused \(model.elapsedString)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.bar)
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch nav.selection ?? .record {
        case .record:     ControlPanelView(model: model, embedded: true)
        case .presenter:  PresenterPane(model: model)
        case .library:    LibraryPane(library: library, saver: saver, share: share,
                                          openSharingSettings: { nav.selection = .settings })
        case .sharedLinks: SharedLinksPane(share: share, openSharingSettings: { nav.selection = .settings })
        case .transcribe: TranscribePane(model: transcribe)
        case .projects:   ProjectsPane(library: library)
        case .diagnostics: DiagnosticsPane(model: model)
        case .settings:   SettingsPane(model: model, library: library, share: share)
        }
    }
}

// MARK: - Shared header

struct SectionHeader: View {
    let title: String
    var subtitle: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.title2.bold())
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct Thumb: View {
    let url: URL
    @ObservedObject var library: LibraryModel
    var body: some View {
        Group {
            if let img = library.thumbnails[url] {
                Image(nsImage: img).resizable().scaledToFill()
            } else {
                ZStack {
                    Color.black.opacity(0.4)
                    Image(systemName: "film").foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 120, height: 72)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Library pane (recordings)

struct LibraryPane: View {
    @ObservedObject var library: LibraryModel
    @ObservedObject var saver: MP4SaveController
    @ObservedObject var share: ShareCoordinator
    var openSharingSettings: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                SectionHeader(title: "Library",
                              subtitle: "Recordings are saved to your Downloads folder and stay on this Mac")
                Button { library.onOpenFolder?() } label: {
                    Label("Open Folder", systemImage: "folder")
                }
                Button { library.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }

            if library.recordings.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let sel = selected {
                            RecordingDetailView(recording: sel, library: library, saver: saver, share: share,
                                                openSharingSettings: openSharingSettings)
                                .padding(.bottom, 8)
                        }
                        LazyVStack(spacing: 8) {
                            ForEach(library.recordings) { rec in row(rec) }
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            library.refresh()
            if selected == nil { library.selectedURL = library.recordings.first?.url }
        }
    }

    private var selected: Recording? {
        guard let u = library.selectedURL else { return nil }
        return library.recordings.first { $0.url == u }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "film.stack").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("No recordings yet").font(.headline)
            Text("Recordings you make appear here.").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ rec: Recording) -> some View {
        let isSelected = library.selectedURL == rec.url
        return HStack(spacing: 12) {
            Thumb(url: rec.url, library: library)
            VStack(alignment: .leading, spacing: 2) {
                Text(rec.name).fontWeight(.medium).lineLimit(1)
                Text(library.dateText(rec.date) + (library.durations[rec.url].map { " · \($0)" } ?? "") + shareBadge(rec))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            iconButton("arrow.up.forward.app", "Open in QuickTime Player") { library.onPlay?(rec.url) }
            iconButton("folder", "Reveal in Finder") { library.onReveal?(rec.url) }
            iconButton("captions.bubble", "Transcribe") { library.onTranscribe?(rec.url) }
            ShareLink(item: rec.url) { Image(systemName: "square.and.arrow.up") }
                .labelStyle(.iconOnly)
                .help("Send the file (AirDrop, Mail, Messages…)")
            iconButton("trash", "Move to Trash") { library.onDelete?(rec.url) }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10)
            .fill(isSelected ? Color.accentColor.opacity(0.15) : Color(nsColor: .controlBackgroundColor)))
        .contentShape(Rectangle())
        .onTapGesture { library.selectedURL = rec.url }
    }

    private func shareBadge(_ rec: Recording) -> String {
        if case .ready = share.phase(for: rec.url) { return " · link shared" }
        return ""
    }

    private func iconButton(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.borderless)
            .help(help)
    }
}

// MARK: - Projects pane (editable PiP projects)

struct ProjectsPane: View {
    @ObservedObject var library: LibraryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "Projects",
                          subtitle: "“Edit later” recordings — reposition the camera circle, then export")

            if library.projects.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.below.rectangle")
                        .font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("No projects yet").font(.headline)
                    Text("Turn on “Edit later” in Record to create one.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(library.projects) { proj in row(proj) }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { library.refresh() }
    }

    private func row(_ proj: ProjectRef) -> some View {
        HStack(spacing: 12) {
            Thumb(url: proj.screenURL, library: library)
            VStack(alignment: .leading, spacing: 2) {
                Text(proj.name).fontWeight(.medium).lineLimit(1)
                Text(library.dateText(proj.date) + " · editable")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { library.onEditProject?(proj) } label: {
                Label("Edit", systemImage: "pencil")
            }
            .buttonStyle(.borderedProminent).tint(.orange)
            Button { library.onReveal?(proj.folder) } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless).help("Reveal in Finder")
            Button { library.onDeleteProject?(proj) } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).help("Delete project")
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

// MARK: - Settings pane

struct SettingsPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var library: LibraryModel
    @ObservedObject var share: ShareCoordinator

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SectionHeader(title: "Settings")

                group("Recording defaults") {
                    Picker("Quality", selection: $model.quality) {
                        ForEach(RecordingQuality.allCases) { Text($0.label).tag($0) }
                    }
                    .disabled(model.isActive)
                    Text(model.quality.detail).font(.caption).foregroundStyle(.secondary)
                    Toggle("Capture system audio by default", isOn: $model.systemAudioEnabled)
                }

                group("Library") {
                    HStack {
                        Text("Recordings folder").foregroundStyle(.secondary)
                        Spacer()
                        Button("Open") { library.onOpenFolder?() }
                    }
                    Text("~/Downloads (recordings stay on this Mac)").font(.caption).foregroundStyle(.tertiary)
                }

                group("Sharing") {
                    SharingSettingsSection(share: share)
                }

                group("Updates") {
                    HStack {
                        Text("Version \(appVersion)").foregroundStyle(.secondary)
                        Spacer()
                        Button("Check for Updates") { model.checkForUpdates?() }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 620, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var appVersion: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(v) (\(b))"
    }

    @ViewBuilder
    private func group<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(.caption.bold()).foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
    }
}
