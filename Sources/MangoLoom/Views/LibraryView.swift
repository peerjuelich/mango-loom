import SwiftUI

/// Browsable list of recordings with thumbnails and per-item actions.
struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    @State private var isDropTarget = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "play.rectangle.on.rectangle.fill").foregroundStyle(.orange)
                Text("Recordings").font(.headline)
                Spacer()
                Button { model.onImportPicker?() } label: { Label("Transcribe File", systemImage: "captions.bubble") }
                Button { model.onOpenFolder?() } label: { Label("Open Folder", systemImage: "folder") }
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
            }
            .padding(12)
            Divider()

            if model.recordings.isEmpty && model.projects.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "square.and.arrow.down.on.square").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("Drop a video or audio file here to transcribe").foregroundStyle(.secondary)
                    Text("…or use “Transcribe File” above. Your own recordings are saved to ~/Downloads")
                        .font(.caption).foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if !model.projects.isEmpty {
                            sectionHeader("Editable projects")
                            ForEach(model.projects) { projectRow($0) }
                        }
                        if !model.recordings.isEmpty {
                            sectionHeader("Recordings")
                            ForEach(model.recordings) { rec in row(rec) }
                        }
                    }
                    .padding(12)
                }
            }
        }
        .frame(width: 480, height: 580)
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.orange, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            model.onTranscribe?(url)
            return true
        } isTargeted: { isDropTarget = $0 }
        .onAppear { model.refresh() }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption.bold()).foregroundStyle(.secondary)
            .padding(.top, 4)
    }

    private func projectRow(_ project: ProjectRef) -> some View {
        HStack(spacing: 12) {
            thumbnailImage(project.screenURL)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.below.rectangle").foregroundStyle(.orange)
                    Text(project.name).fontWeight(.medium).lineLimit(1)
                }
                Text(model.dateText(project.date) + " · editable").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 2) {
                Button { model.onEditProject?(project) } label: { Label("Edit", systemImage: "pencil") }
                    .buttonStyle(.borderedProminent).controlSize(.small).tint(.orange)
                Button { model.onReveal?(project.folder) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help("Reveal in Finder")
                Button { model.onDeleteProject?(project) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Delete project")
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func thumbnailImage(_ url: URL) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.4))
            if let img = model.thumbnails[url] {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: "film").foregroundStyle(.secondary)
            }
        }
        .frame(width: 104, height: 64)
    }

    private func row(_ rec: Recording) -> some View {
        HStack(spacing: 12) {
            thumbnail(rec)
                .onTapGesture { model.onPlay?(rec.url) }

            VStack(alignment: .leading, spacing: 3) {
                Text(rec.name).fontWeight(.medium).lineLimit(1)
                Text(subtitle(rec)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()

            HStack(spacing: 2) {
                iconButton("play.fill", help: "Play") { model.onPlay?(rec.url) }
                iconButton("folder", help: "Reveal in Finder") { model.onReveal?(rec.url) }
                iconButton("square.and.arrow.down", help: "Save a copy to Downloads") {
                    model.onSaveToDownloads?(rec.url)
                }
                iconButton("captions.bubble", help: "Transcribe (on-device, free)") {
                    model.onTranscribe?(rec.url)
                }
                ShareLink(item: rec.url) { Image(systemName: "square.and.arrow.up") }
                    .labelStyle(.iconOnly)
                iconButton("trash", help: "Move to Trash") { model.onDelete?(rec.url) }
            }
            .buttonStyle(.borderless)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func thumbnail(_ rec: Recording) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.4))
            if let img = model.thumbnails[rec.url] {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: "film").foregroundStyle(.secondary)
            }
        }
        .frame(width: 104, height: 64)
        .contentShape(Rectangle())
    }

    private func subtitle(_ rec: Recording) -> String {
        var s = model.dateText(rec)
        if let d = model.durations[rec.url] { s += " · \(d)" }
        return s
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .help(help)
    }
}

/// Shown after a recording finishes — offers Downloads copy / Share / Reveal / Library.
struct RecordingSavedView: View {
    @ObservedObject var library: LibraryModel
    let url: URL
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Recording saved").font(.headline)
                Spacer()
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.4))
                if let img = library.thumbnails[url] {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    Image(systemName: "film").font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .frame(height: 150)
            .onTapGesture { library.onPlay?(url) }

            Text(url.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text("Stored in your Mango Loom library").font(.caption2).foregroundStyle(.tertiary)

            Button { library.onSaveToDownloads?(url); onDismiss() } label: {
                Label("Save a copy to Downloads", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(.orange)

            Button { library.onTranscribe?(url); onDismiss() } label: {
                Label("Transcribe (on-device, free)", systemImage: "captions.bubble")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            HStack(spacing: 8) {
                ShareLink(item: url) {
                    Label("Share", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }
                Button { library.onReveal?(url); onDismiss() } label: {
                    Label("Reveal", systemImage: "folder").frame(maxWidth: .infinity)
                }
                Button { library.onOpenLibrary?(); onDismiss() } label: {
                    Label("Library", systemImage: "play.rectangle.on.rectangle").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(16)
        .frame(width: 340)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.1)))
    }
}
