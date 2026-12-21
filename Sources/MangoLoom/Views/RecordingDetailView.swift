import AVKit
import SwiftUI

/// Inline player for a recording (AVKit, with scrubbing).
struct InlinePlayerView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        v.videoGravity = .resizeAspect
        v.player = AVPlayer(url: url)
        return v
    }

    func updateNSView(_ v: AVPlayerView, context: Context) {
        if (v.player?.currentItem?.asset as? AVURLAsset)?.url != url {
            v.player?.pause()
            v.player = AVPlayer(url: url)
        }
    }

    static func dismantleNSView(_ v: AVPlayerView, coordinator: ()) {
        v.player?.pause()
        v.player = nil
    }
}

/// The selected recording: preview, then save an MP4 or create a share link.
struct RecordingDetailView: View {
    let recording: Recording
    @ObservedObject var library: LibraryModel
    @ObservedObject var saver: MP4SaveController
    @ObservedObject var share: ShareCoordinator
    var openSharingSettings: () -> Void = {}
    @State private var confirmRevoke = false
    @State private var showingAccess = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            InlinePlayerView(url: recording.url)
                .frame(maxWidth: .infinity)
                .frame(height: 300)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(recording.name).font(.headline).lineLimit(1).textSelection(.enabled)
                    Text(library.dateText(recording.date) + (library.durations[recording.url].map { " · \($0)" } ?? "")
                         + " · on this Mac")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { library.onTranscribe?(recording.url) } label: { Label("Transcribe", systemImage: "captions.bubble") }
                Button { library.onReveal?(recording.url) } label: { Image(systemName: "folder") }.help("Reveal in Finder")
                Button { library.onDelete?(recording.url) } label: { Image(systemName: "trash") }.help("Move to Trash")
            }

            HStack(alignment: .top, spacing: 12) {
                saveBox
                shareBox
            }
        }
    }

    // MARK: Save as MP4 (local, always available)

    private var saveBox: some View {
        box {
            Label("Save as MP4", systemImage: "square.and.arrow.down").font(.subheadline.bold())
            switch saver.phase(for: recording.url) {
            case .idle:
                Text("A copy that plays anywhere (H.264 + AAC). Stays on this Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Save as MP4…") { saver.saveAsMP4(recording.url) }
            case .exporting(let p):
                ProgressView(value: p) { Text("Exporting… \(Int(p * 100))%").font(.caption) }
                Button("Cancel") { saver.cancel(recording.url) }
            case .saved(let url):
                Text("Saved \(url.lastPathComponent)").font(.caption).lineLimit(2)
                HStack {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    Button("Save another…") { saver.dismiss(recording.url); saver.saveAsMP4(recording.url) }
                }
            case .failed(let msg):
                Text(msg).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                Button("Try Again…") { saver.dismiss(recording.url); saver.saveAsMP4(recording.url) }
            }
        }
    }

    // MARK: Share link (optional, explicit upload)

    private var shareBox: some View {
        box {
            Label("Share link", systemImage: "link").font(.subheadline.bold())
            if !share.isConfigured {
                Text("Optional. Add a share server to create links — until then nothing is ever uploaded.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Set Up Sharing…") { openSharingSettings() }
            } else {
                switch share.phase(for: recording.url) {
                case .idle:
                    consent
                    Button("Create Private Link…") { showingAccess = true }
                        .buttonStyle(.borderedProminent).tint(.orange)
                case .preparing(let p):
                    ProgressView(value: p) { Text("Preparing web copy… \(Int(p * 100))%").font(.caption) }
                    Button("Cancel") { share.cancel(recording.url) }
                case .uploading(let p):
                    ProgressView(value: p) { Text("Uploading to \(share.serverHost)… \(Int(p * 100))%").font(.caption) }
                    Button("Pause") { share.cancel(recording.url) }
                case .ready(let url):
                    Text(url.absoluteString).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                    Text(readyNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Copy Link") { share.copyLink(for: recording.url) }
                        Button("Revoke…") { confirmRevoke = true }
                    }
                case .failed(let msg):
                    Text(msg).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    Button("Retry…") { showingAccess = true }
                }
            }
        }
        .sheet(isPresented: $showingAccess) {
            PrivateShareSheet(share: share, recording: recording.url)
        }
        .confirmationDialog("Revoke this link?", isPresented: $confirmRevoke) {
            Button("Revoke Link", role: .destructive) { Task { await share.revokeLink(for: recording.url) } }
        } message: {
            Text("The link stops working right away and the uploaded copy is deleted from \(share.serverHost). Your recording stays on this Mac.")
        }
    }

    private var consent: some View {
        Text("Uploads a copy to \(share.serverHost). Choose a password and expiry before uploading. Your original stays on this Mac.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var readyNote: String {
        let exp = share.record(for: recording.url)?.expiresDate.map { " until \(ShareCoordinator.dateText($0))" } ?? ""
        return "Password required. Available\(exp)."
    }

    private func box<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) { content() }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

struct PrivateShareSheet: View {
    @ObservedObject var share: ShareCoordinator
    let recording: URL
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirmation = ""
    @State private var seconds = 86400
    @State private var visible = false

    var body: some View {
        let access = ShareAccess(password: password, ttlSeconds: seconds)
        VStack(alignment: .leading, spacing: 14) {
            Label("Create private link", systemImage: "lock.fill").font(.title2.bold())
            Text(recording.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Text("Anyone with both the link and password can watch. Send the password separately and keep a copy. Mango Loom won’t save it.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if visible { TextField("Password", text: $password) }
                else { SecureField("Password", text: $password) }
                Button { visible.toggle() } label: {
                    Image(systemName: visible ? "eye.slash" : "eye")
                }.help(visible ? "Hide password" : "Show password")
            }
            SecureField("Confirm password", text: $confirmation)
            Text(!confirmation.isEmpty && confirmation != password ? "Passwords don’t match." : "Use at least 12 characters.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Expires after", selection: $seconds) {
                Text("1 hour").tag(3600)
                Text("1 day").tag(86400)
                Text("3 days").tag(259200)
                Text("7 days").tag(604800)
                Text("30 days").tag(2592000)
            }.pickerStyle(.menu)
            Divider()
            Text("Uploads a web copy to \(share.serverHost). The timer starts when the upload finishes.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Upload & Copy Link") {
                    share.share(recording, access: access)
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!access.valid || password != confirmation)
            }
        }
        .textFieldStyle(.roundedBorder).padding(24).frame(width: 440)
        .onAppear { seconds = share.record(for: recording)?.ttlSeconds ?? 86400 }
    }
}

// MARK: - Shared Links pane

struct SharedLinksPane: View {
    @ObservedObject var share: ShareCoordinator
    var openSharingSettings: () -> Void = {}
    @State private var toRevoke: RemoteVideo?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                SectionHeader(title: "Shared Links",
                              subtitle: share.isConfigured
                                ? "Links you created on \(share.serverHost). Send passwords separately. Revoke a link at any time."
                                : "Sharing is optional and off. Recordings stay on this Mac.")
                if share.isConfigured {
                    Button { Task { await share.refreshLinks() } } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(share.isLoadingLinks)
                }
            }
            if !share.isConfigured {
                VStack(spacing: 8) {
                    Image(systemName: "link").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("No share server set up").font(.headline)
                    Button("Set Up Sharing…") { openSharingSettings() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if let err = share.linksError {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
                let visible = share.links.filter { $0.status != "abandoned" && $0.status != "rejected" }
                if visible.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "link").font(.system(size: 40)).foregroundStyle(.secondary)
                        Text("No links yet").font(.headline)
                        Text("Select a recording in Library and click Create Private Link.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) { ForEach(visible) { row($0) } }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await share.refreshLinks() }
        .confirmationDialog("Revoke this link?", isPresented: Binding(get: { toRevoke != nil }, set: { if !$0 { toRevoke = nil } })) {
            Button("Revoke Link", role: .destructive) {
                if let v = toRevoke { Task { await share.revoke(videoID: v.id) } }
            }
        } message: {
            Text("The link stops working right away and the uploaded copy is deleted. Your recording stays on this Mac.")
        }
    }

    private func row(_ v: RemoteVideo) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(v.title.isEmpty ? "Removed video" : v.title).fontWeight(.medium).lineLimit(1)
                Text(statusLine(v)).font(.caption).foregroundStyle(.secondary)
                if v.watchURL != nil {
                    Text(v.url).font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            Spacer()
            if v.watchURL != nil {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(v.url, forType: .string)
                }
                Button { if let u = v.watchURL { NSWorkspace.shared.open(u) } } label: { Image(systemName: "safari") }
                    .help("Open in browser")
            }
            if v.isLive {
                Button("Revoke…") { toRevoke = v }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func statusLine(_ v: RemoteVideo) -> String {
        let size = ByteCountFormatter.string(fromByteCount: v.sizeBytes, countStyle: .file)
        switch v.status {
        case "ready":
            guard v.passwordProtected == true else { return "Legacy link. Revoke it and create a private link." }
            guard v.watchURL != nil else { return "Link expired or unavailable" }
            return "Password protected · \(size) · expires \(v.expiresDate.map(ShareCoordinator.dateText) ?? "?")"
        case "uploading": return "Upload not finished · \(size) — Retry from the recording in Library"
        case "revoked": return "Revoked · file deleted"
        case "expired": return "Expired · viewing disabled"
        default: return v.status
        }
    }
}

// MARK: - Settings ▸ Sharing

struct SharingSettingsSection: View {
    @ObservedObject var share: ShareCoordinator
    @State private var testing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Each link requires a password and expires when you choose. Only the web copy of a recording you explicitly share is uploaded.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Share server (e.g. https://share.example.com)", text: $share.serverAddress)
                .textFieldStyle(.roundedBorder)
                .disabled(share.hasActiveUploads || testing)
            SecureField("Invite code (if the server needs one)", text: $share.inviteCode)
                .textFieldStyle(.roundedBorder)
            HStack {
                Button(testing ? "Testing…" : "Test Connection") {
                    testing = true
                    Task { await share.testConnection(); testing = false }
                }
                .disabled(share.serverAddress.isEmpty || testing)
                if let m = share.connectionMessage {
                    Text(m).font(.caption).foregroundStyle(share.serverConfig == nil ? .red : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let c = share.serverConfig {
                Text("\(c.visibility) \(c.retention)").font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Run your own server: see share-server/ and docs/SHARING.md in the source.")
                .font(.caption).foregroundStyle(.tertiary)
        }
    }
}
