import AppKit
import SwiftUI
import AVFoundation
import ScreenCaptureKit
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = AppModel()
    let camera = CameraManager()
    let recorder = RecordingController()
    let library = LibraryModel()
    let updater = Updater()

    private var bubbleWindow: CameraBubbleWindow!
    private var bubbleControls: BubbleControlsWindow!
    private var bubbleMenu: BubbleMenuWindow!
    private var notesWindow: NotesWindow!
    private var regionIndicator: RegionIndicatorWindow!
    private var savedPanel: SavedPanel!
    private let transcriber = Transcriber()
    private var transcriptPanel: TranscriptPanel?
    private var transcriptionTask: Task<Void, Never>?
    private var meetingQueue: Task<Void, Never>?
    private var pendingTranscripts = 0
    private var mainWindow: MainWindow?
    private let nav = NavModel()
    private let transcribeModel = TranscribeModel()
    private let mp4Saver = MP4SaveController()
    private let share = ShareCoordinator()
    private var editorWindow: EditorWindow?
    private var editableSession = false {
        didSet { model.isEditableSession = editableSession }
    }
    private var finishingEdit = false
    private var quitAfterSave = false
    private var exportingEdit = false
    private var editableCamURL: URL?
    private var recordingMicID = ""        // mic bound at recording start
    private var pendingMicRebind = false   // mic was unplugged mid-recording
    private var savedBubbleEnabled = true  // restored when leaving meeting mode
    private var savedSystemAudio = false
    private var areaSelector: AreaSelectorWindow?
    private var statusItem: NSStatusItem?
    private var recordMenuItem: NSMenuItem?
    private var finishMenuItem: NSMenuItem?
    private var timer: Timer?
    private var spaceRefresh: Task<Void, Never>?
    private var pillHoverShown = false
    private var segmentStart: Date?
    private var clipDurations: [TimeInterval] = []
    private var replacedDuration: TimeInterval?
    private var hiddenToDock = false
    private var bubbleShown = false   // true once the bubble is on screen this session (avoids re-snapping)

    /// Re-check permissions when the user comes back (e.g. from System Settings)
    /// so the warnings in the Record pane clear on their own.
    func applicationDidBecomeActive(_ notification: Notification) {
        refreshCameraAuth()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.session()
        requestPermissions()
        buildWindows()
        buildMainWindow()
        setupStatusItem()
        wireModel()
        wireTranscribeSection()
        reloadDevices()
        applyBubbleVisibilityAndLayout()
        observeDeviceChanges()
        for event in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceChanged(_:)),
                                                               name: event, object: nil)
        }
        // Rescue any recording left behind by a crash / kill mid-save.
        let pending = RecordingController.pendingSessions()
        if !pending.isEmpty {
            Task {
                let remaining = await Task.detached(priority: .utility) {
                    RecordingController.recoverOrphans(pending)
                }.value
                library.refresh()
                if remaining > 0, !model.isActive {
                    model.statusMessage = "Some clips remain in Movies/Mango Loom. Check Downloads access and free space, then reopen to retry."
                }
            }
        }
        wireUpdater()
        mainWindow?.present()
        // Scripted end-to-end check: `Mango Loom.app/Contents/MacOS/MangoLoom --selftest`
        // arms, records ~8 s, stops, verifies the saved file, logs every step, quits.
        if ProcessInfo.processInfo.arguments.contains("--selftest") { runSelfTest() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        transcriptionTask?.cancel()
        transcribeModel.reset()
        Log.write("──────── SESSION END ────────")
    }

    /// Automated end-to-end smoke test of the core recording flow, driven from
    /// inside the app so it exercises the REAL windows, capture and save paths.
    /// Everything it observes goes to the log; it quits when done.
    private func runSelfTest() {
        Log.write("SELFTEST begin")
        func windowReport(_ label: String) {
            let bw = bubbleWindow!, pc = bubbleControls!
            Log.write("SELFTEST \(label): bubble visible=\(bw.isVisible) level=\(bw.level.rawValue) frame=\(Int(bw.frame.minX)),\(Int(bw.frame.minY)) \(Int(bw.frame.width))x\(Int(bw.frame.height)) · pill visible=\(pc.isVisible) level=\(pc.level.rawValue) frame=\(Int(pc.frame.minX)),\(Int(pc.frame.minY)) \(Int(pc.frame.width))x\(Int(pc.frame.height)) · pillAboveBubble=\(pc.level.rawValue > bw.level.rawValue)")
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            Log.write("SELFTEST step 1: arm")
            armRecording()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            windowReport("armed")
            Log.write("SELFTEST step 2: start recording")
            beginRecording()
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            windowReport("mid-recording")
            Log.write("SELFTEST mid-recording phase=\(model.phase) status=\(model.statusMessage)")
            Log.write("SELFTEST step 3: stop")
            finishRecording()
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            let url = model.lastRecordingURL
            let size = url.map { RecordingController.fileSize($0) } ?? 0
            var verdict = "FAIL"
            if let url, size > 500_000 {
                let v = await RecordingController.validate(url)
                verdict = v.ok ? "PASS (\(v.info))" : "FAIL invalid file (\(v.info))"
            } else {
                verdict = "FAIL — no output file (size=\(size))"
            }
            Log.write("SELFTEST result: \(verdict) — saved=\(url?.path ?? "nil") status=\(model.statusMessage)")
            if let url, verdict.hasPrefix("PASS") {
                for line in await SelfTestChecks.run(on: url) { Log.write("SELFTEST \(line)") }
            }
            Log.write("SELFTEST end — quitting")
            NSApp.terminate(nil)
        }
    }

    private func buildMainWindow() {
        mainWindow = MainWindow(model: model, library: library, transcribe: transcribeModel, nav: nav,
                                saver: mp4Saver, share: share)
        mainWindow?.delegate = self
    }

    private func wireTranscribeSection() {
        transcribeModel.availableLocales = Transcriber.supportedLocales()
        transcribeModel.onMeetingSaved = { [weak self] movie, file in
            self?.library.meetingTranscripts[movie] = file
            self?.library.meetingStatus[movie] = "Meeting transcript saved."
        }
        library.onSpeakersChanged = { [weak self] movie, speakers in
            guard let t = self?.transcribeModel, t.currentURL == movie else { return }
            t.setSpeakers(speakers)
        }
        transcribeModel.corrections = UserDefaults.standard.string(forKey: "transcribeCorrections")
            ?? "NADN = n8n\nNHN = n8n"
        transcribeModel.onCorrectionsChanged = { text in
            UserDefaults.standard.set(text, forKey: "transcribeCorrections")
        }
        transcribeModel.vocabulary = UserDefaults.standard.string(forKey: "transcribeVocabulary") ?? ""
        transcribeModel.onVocabularyChanged = { text in
            UserDefaults.standard.set(text, forKey: "transcribeVocabulary")
        }
        transcribeModel.includeTimestamps = UserDefaults.standard.bool(forKey: "transcribeTimestamps")
        transcribeModel.onTimestampsChanged = { on in
            UserDefaults.standard.set(on, forKey: "transcribeTimestamps")
        }
        transcribeModel.onPickFile = { [weak self] in self?.importMediaAndTranscribe() }
        transcribeModel.onStart = { [weak self] url, locale in self?.transcribe(url, locale: locale) }
        transcribeModel.onCancel = { [weak self] in self?.transcriptionTask?.cancel() }
    }

    // MARK: Updates

    private var updateHUD: NSPanel?
    private weak var hudLabel: NSTextField?

    private func wireUpdater() {
        updater.canInstall = { [weak self] in
            guard let self else { return false }
            return self.recorder.canStart && !self.model.isStarting && !self.model.isSaving &&
                !self.share.hasActiveUploads && !self.mp4Saver.isExporting &&
                self.transcribeModel.phase != .running && !self.exportingEdit && self.pendingTranscripts == 0
        }
        updater.onUpdateAvailable = { [weak self] info, userInitiated in
            guard userInitiated || NSApp.isActive else { return }
            self?.promptUpdate(info)
        }
        updater.onUpToDate = { [weak self] in
            self?.infoAlert("You're up to date",
                            "Mango Loom \(self?.updater.currentVersion ?? "") is the latest version.")
        }
        updater.onStatus = { [weak self] msg in
            if msg.hasPrefix("Update paused") {
                self?.hideHUD()
                self?.model.statusMessage = msg
            } else {
                self?.showUpdateHUD(msg)
            }
        }
        model.checkForUpdates = { [weak self] in
            guard self?.updater.canInstall() == true else {
                self?.model.statusMessage = "Check for updates after your recording or export finishes."
                return
            }
            if self?.hiddenToDock == true { self?.restoreFromDock() }
            self?.updater.check(userInitiated: true)
        }
        // Quiet auto-check shortly after launch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            self?.updater.check(userInitiated: false)
        }
    }

    @objc private func checkUpdatesFromMenu() { model.checkForUpdates?() }

    private func promptUpdate(_ info: UpdateInfo) {
        guard updater.canInstall(), !updater.installing else { return }
        let alert = NSAlert()
        alert.messageText = "Update available — Mango Loom \(info.version)"
        alert.informativeText = info.notes?.isEmpty == false
            ? info.notes! : "A newer version is ready to install."
        alert.addButton(withTitle: "Install & Relaunch")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn { updater.install(info) }
    }

    private func infoAlert(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func showUpdateHUD(_ text: String) {
        if text.lowercased().contains("failed") {
            updateHUD?.orderOut(nil)
            infoAlert("Update failed", text)
            return
        }
        if updateHUD == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 96),
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
            effect.material = .hudWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = 16
            effect.layer?.masksToBounds = true
            let spinner = NSProgressIndicator(frame: NSRect(x: 22, y: 34, width: 28, height: 28))
            spinner.style = .spinning
            spinner.startAnimation(nil)
            let label = NSTextField(labelWithString: text)
            label.frame = NSRect(x: 62, y: 30, width: 240, height: 36)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.lineBreakMode = .byTruncatingTail
            effect.addSubview(spinner)
            effect.addSubview(label)
            panel.contentView = effect
            hudLabel = label
            updateHUD = panel
        }
        hudLabel?.stringValue = text
        if let panel = updateHUD, let v = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: v.midX - panel.frame.width / 2,
                                         y: v.midY - panel.frame.height / 2))
            panel.orderFrontRegardless()
        }
    }

    private func observeDeviceChanges() {
        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification,
                     AVCaptureDevice.wasDisconnectedNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.handleDeviceChange() }
            }
        }
        // Fast User Switching: when the user switches to another macOS account, free
        // the camera (unless we're actively recording) so the other user — or the
        // iPhone as a Continuity Camera — can use it.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.releaseCameraForOtherUser() }
        }
    }

    /// Give up the camera device when we're not actively recording.
    private func releaseCameraForOtherUser() {
        if model.armed { cancelArm() }              // positioning → cancel (hides bubble, stops camera)
        else if !model.isActive { camera.stop() }   // idle → ensure the device is released
    }

    /// Prefer a wired (USB-C) mic over the built-in one — a DJI Mic Mini wins
    /// when several wired mics are connected — so plugging one in is enough;
    /// no trip to the picker. Bluetooth/wireless mics are never auto-picked.
    private func autoSelectMic() {
        if model.manuallyPickedMic, model.selectedMicID.isEmpty || model.mics.contains(where: { $0.id == model.selectedMicID }) { return }
        if let preferred = Devices.preferredMic(from: model.mics), model.selectedMicID != preferred.id {
            model.selectedMicID = preferred.id
            Log.write("MIC auto-connected — \(preferred.name)")
        } else if !model.mics.contains(where: { $0.id == model.selectedMicID }) {
            model.selectedMicID = model.mics.first?.id ?? ""
        }
    }

    private func handleDeviceChange() {
        refreshCameraAuth()
        model.cameras = Devices.cameras()
        model.mics = Devices.mics()
        Log.write("DEVICES changed — cams=\(model.cameras.map(\ .name)) mics=\(model.mics.map(\ .name))")
        // Only touch the camera when the SELECTED one actually vanished — don't
        // rebind on every unrelated device blip (e.g. an iPhone mic toggling).
        if !model.cameras.contains(where: { $0.id == model.selectedCameraID }) {
            // The didSet on selectedCameraID re-selects and updates the placeholder.
            model.selectedCameraID = model.cameras.first?.id ?? ""
        }
        if model.phase == .idle && !model.isStarting { autoSelectMic() }

        guard model.phase != .idle, !recordingMicID.isEmpty else { return }
        let present = model.mics.contains { $0.id == recordingMicID }

        // With the mic captured separately it's pinned to its device and immune
        // to other devices coming/going — only flag a warning if OUR mic dropped.
        if recorder.usesSeparateMic, !present {
            changeSource { [weak self] in self?.model.selectedMicID = "" }
            return
        }

        // In-stream mic (system-audio recordings): ScreenCaptureKit binds the mic
        // at start and won't follow a reconnect, so re-acquire it as a new clip.
        if !present {
            pendingMicRebind = true
        } else if pendingMicRebind {
            pendingMicRebind = false
            if !editableSession, model.phase == .recording {
                Task { await recorder.pause(); await recorder.resume() }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard (recorder.isSaving && !editableSession) || pendingTranscripts > 0 else { return .terminateNow }
        quitAfterSave = true
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: Setup

    private func buildWindows() {
        // Camera bubble — the only window captured in the recording. Shown only
        // while a recording is active; all settings live in the main window.
        bubbleWindow = CameraBubbleWindow(previewLayer: camera.previewLayer)
        bubbleWindow.onMove = { [weak self] in
            self?.layoutBubbleAttachments()
            self?.recordBubbleLayout()
        }
        // Tapping your own face must always bring the controls (this was unwired
        // for several builds — clicking the bubble silently did nothing).
        bubbleWindow.onClick = { [weak self] in
            guard let self else { return }
            Log.write("BUBBLE clicked — revealing controls")
            self.layoutBubbleAttachments()
            self.setPillShown(true)
        }

        // Options menu + Pause/Continue/Stop controls on the bubble.
        bubbleControls = BubbleControlsWindow(
            onMenu: { [weak self] in self?.showBubbleMenu() },
            onStart: { [weak self] in self?.beginRecording() },
            onPrimary: { [weak self] in
                guard let self else { return }
                if self.model.phase == .recording { self.pauseRecording() }
                else if self.model.phase == .paused { self.resumeRecording() }
            },
            onRetake: { [weak self] in self?.retakeRecording() },
            onStop: { [weak self] in self?.finishRecording() })
        bubbleMenu = BubbleMenuWindow()

        // Notes
        notesWindow = NotesWindow(model: model)

        // Selected-area outline (hidden until an area is chosen)
        regionIndicator = RegionIndicatorWindow { [weak self] in
            self?.model.dismissCaptureArea()
        }

        // Post-recording "saved" card.
        savedPanel = SavedPanel(library: library)
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "record.circle",
                                     accessibilityDescription: "Mango Loom")
        let menu = NSMenu()
        menu.addItem(withTitle: "Show Control Panel",
                     action: #selector(showControlPanel), keyEquivalent: "")
        menu.addItem(withTitle: "Recordings…",
                     action: #selector(openLibraryFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "Transcribe a File…",
                     action: #selector(transcribeFileFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "Check for Updates…",
                     action: #selector(checkUpdatesFromMenu), keyEquivalent: "")
        let rec = NSMenuItem(title: "Start Recording",
                             action: #selector(toggleRecordingFromMenu), keyEquivalent: "")
        menu.addItem(rec)
        let finish = NSMenuItem(title: "Finish & Save Recording",
                                action: #selector(finishFromMenu), keyEquivalent: "")
        finish.isEnabled = false
        menu.addItem(finish)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Mango Loom",
                     action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
        recordMenuItem = rec
        finishMenuItem = finish
        for menuItem in menu.items where menuItem.action != #selector(NSApplication.terminate(_:)) {
            menuItem.target = self
        }
    }

    @objc private func showControlPanel() {
        reloadDevices()
        refreshCameraAuth()
        nav.selection = .record
        mainWindow?.present()
    }

    /// Keep the on-bubble controls pill positioned on the bubble as it moves,
    /// shown only while a recording is active.
    private func layoutBubbleAttachments() {
        guard let bubbleWindow, let bubbleControls else { return }
        bubbleControls.setPhase(model.phase)
        bubbleControls.setEditable(editableSession)

        // Controls (the ● record button, then pause/stop) ride on the bubble while
        // positioning (armed) and throughout the recording.
        if shouldShowBubble {
            let bf = bubbleWindow.frame
            let cs = bubbleControls.pillSize
            var pill = NSRect(x: bf.midX - cs.width / 2, y: bf.minY + 18, width: cs.width, height: cs.height)
            if let visible = bubbleWindow.screen?.visibleFrame {
                pill.origin.x = min(max(pill.minX, visible.minX), visible.maxX - cs.width)
                pill.origin.y = min(max(pill.minY, visible.minY), visible.maxY - cs.height)
            }
            bubbleControls.setFrame(pill, display: true)
            setPillShown(true)
        } else if model.isActive && areaSelector == nil && !hiddenToDock {
            if let visible = NSScreen.screens.first(where: { $0.displayID == CGMainDisplayID() })?.visibleFrame {
                let size = bubbleControls.pillSize
                bubbleControls.setFrame(NSRect(x: visible.maxX - size.width - 20, y: visible.maxY - size.height - 14,
                                               width: size.width, height: size.height), display: true)
            }
            setPillShown(true)
        } else {
            setPillShown(false)
        }
    }

    private var shouldShowBubble: Bool {
        model.wantsCameraBubble && !model.selectedCameraID.isEmpty && !model.cameraAccessDenied && !hiddenToDock && areaSelector == nil
    }

    // Keep the exact window admitted by ScreenCaptureKit and the user's drag position.
    // AppKit can finish rearranging windows after the workspace notification.
    @objc private func workspaceChanged(_ notification: Notification) {
        spaceRefresh?.cancel()
        if model.isActive, !shouldShowBubble, !NSApp.isHidden { layoutBubbleAttachments() }
        guard shouldShowBubble, bubbleShown else { return }
        restoreBubbleInSpace()
        spaceRefresh = Task { @MainActor [weak self] in
            // A trackpad swipe can stay between Spaces for several seconds.
            // Recheck after the animation without changing the capture window ID.
            for _ in 0..<12 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, self.shouldShowBubble, self.bubbleShown, !NSApp.isHidden else { return }
                if self.bubbleWindow.isOnActiveSpace && self.bubbleWindow.occlusionState.contains(.visible) &&
                    self.bubbleControls.isOnActiveSpace { return }
                self.restoreBubbleInSpace()
            }
        }
    }

    private func restoreBubbleInSpace() {
        guard shouldShowBubble, bubbleShown, !NSApp.isHidden else { return }
        bubbleWindow.collectionBehavior = .recordingOverlay
        bubbleControls.collectionBehavior = .recordingOverlay
        bubbleWindow.orderFrontRegardless()
        layoutBubbleAttachments()
    }

    private func setPillShown(_ shown: Bool) {
        // NO early-return when already "shown": that guard let the bubble get
        // re-fronted above the pill with no way back (controls invisible while
        // state said visible). Ordering front is idempotent — do it every time.
        if shown != pillHoverShown { Log.write("PILL \(shown ? "shown" : "hidden")") }
        pillHoverShown = shown
        if shown { bubbleControls?.orderFrontRegardless() } else { bubbleControls?.orderOut(nil) }
    }

    // MARK: Hide / restore

    /// Order all of our overlay windows in or out together (without touching the
    /// activation policy). Used both for "hide to Dock" and while picking an area.
    private func setAuxUIHidden(_ hidden: Bool) {
        if hidden {
            bubbleWindow?.orderOut(nil)
            bubbleControls?.orderOut(nil)
            notesWindow?.orderOut(nil)
            regionIndicator?.orderOut(nil)
        } else {
            applyBubbleVisibilityAndLayout()                  // bubble + toggle + popup
            if model.notesVisible { notesWindow?.showBelowCamera() }
            updateRegionIndicator()
        }
    }

    /// Hide everything behind a single Dock icon. Switching to a regular
    /// activation policy gives us exactly one Dock item; clicking it triggers
    /// `applicationShouldHandleReopen` which restores all windows at once.
    @objc private func hideToDock() {
        guard !hiddenToDock else { return }
        hiddenToDock = true
        setAuxUIHidden(true)
        NSApp.setActivationPolicy(.regular)
    }

    private func restoreFromDock() {
        guard hiddenToDock else { return }
        hiddenToDock = false
        NSApp.setActivationPolicy(.accessory)   // back to overlay mode (no Dock icon)
        // Defer showing to the next runloop tick: if we order the windows front
        // in the same pass as the policy switch, AppKit re-hides them while it
        // finishes the transition. After the tick, ordering sticks.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.setAuxUIHidden(false)
            // The regular→accessory round-trip resets the windows' ability to
            // float over other apps' full-screen Spaces; re-assert it.
            self.reassertOverlayBehavior()
        }
    }

    /// Re-apply the all-Spaces / full-screen-overlay collection behavior to every
    /// overlay window (needed after an activation-policy change).
    private func reassertOverlayBehavior() {
        let behavior: NSWindow.CollectionBehavior = .recordingOverlay
        for window in [bubbleWindow, bubbleControls,
                       notesWindow, regionIndicator] as [NSWindow?] {
            window?.collectionBehavior = behavior
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Standard app behavior: clicking the Dock icon reopens the main window.
        if !flag { mainWindow?.present() }
        return true
    }

    @objc private func toggleRecordingFromMenu() {
        switch model.phase {
        case .idle:      beginRecording()
        case .recording: pauseRecording()
        case .paused:    resumeRecording()
        }
    }

    @objc private func finishFromMenu() { finishRecording() }

    @objc private func openLibraryFromMenu() { openLibrary() }

    private func updateStatusItem(phase: RecordingPhase) {
        let symbol: String
        switch phase {
        case .idle:      symbol = "record.circle"
        case .recording: symbol = "pause.circle.fill"
        case .paused:    symbol = "play.circle.fill"
        }
        statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Mango Loom")
        switch phase {
        case .idle:      recordMenuItem?.title = "Start Recording"
        case .recording: recordMenuItem?.title = "Pause Recording"
        case .paused:    recordMenuItem?.title = "Resume Recording"
        }
        finishMenuItem?.isEnabled = phase != .idle
    }

    private func wireModel() {
        model.onCameraChange = { [weak self] id in
            guard let self else { return }
            self.bubbleWindow.setCameraActive(self.camera.selectCamera(id: id))
        }
        model.onMirrorChange = { [weak self] on in
            self?.camera.setMirror(on)
            self?.recordBubbleLayout()
        }
        model.onBubbleEnabledChange = { [weak self] _ in self?.applyBubbleVisibilityAndLayout() }
        model.onBubbleLayoutChange = { [weak self] in self?.refreshBubbleSizeShape() }
        model.onNotesVisibleChange = { [weak self] visible in
            guard let self else { return }
            if visible { self.notesWindow.showBelowCamera() } else { self.notesWindow.orderOut(nil) }
        }
        model.onCaptureModeChange = { [weak self] mode in
            guard let self else { return }
            if mode == .area, self.model.captureRegion == nil { self.presentAreaSelector() }
            self.updateRegionIndicator()
        }
        model.onMeetingModeChange = { [weak self] on in
            guard let self else { return }
            // Never swap capture settings mid-session: the running segment keeps its
            // params anyway, and re-toggling would clobber the saved user settings.
            guard self.model.phase == .idle, !self.model.isStarting else {
                Log.write("meeting-mode toggle ignored mid-session")
                return
            }
            if on {
                self.savedBubbleEnabled = self.model.bubbleEnabled
                self.savedSystemAudio = self.model.systemAudioEnabled
                self.model.bubbleEnabled = false        // no face circle (hides + clean screen)
                self.model.systemAudioEnabled = true     // capture the meeting participants
            } else {
                self.model.bubbleEnabled = self.savedBubbleEnabled
                self.model.systemAudioEnabled = self.savedSystemAudio
            }
        }
        model.requestSelectArea = { [weak self] in self?.presentAreaSelector() }
        model.requestHide = { NSApp.hide(nil) }   // standard app hide (not the old accessory dock-collapse)
        model.requestArm = { [weak self] in self?.armRecording() }
        model.requestCancelArm = { [weak self] in self?.cancelArm() }
        model.requestStart = { [weak self] in self?.beginRecording() }
        model.requestPause = { [weak self] in self?.pauseRecording() }
        model.requestResume = { [weak self] in self?.resumeRecording() }
        model.requestRetake = { [weak self] in self?.retakeRecording() }
        model.requestFinish = { [weak self] in self?.finishRecording() }
        model.requestDiscardAll = { [weak self] in self?.discardAllRecording() }
        model.requestOptions = { [weak self] in self?.showBubbleMenu() }
        model.revealLastRecording = { [weak self] in
            if let url = self?.model.lastRecordingURL {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }

        recorder.startBubble = { [weak self] url, params in
            guard let self, !self.editableSession,
                  self.model.bubbleEnabled, !self.model.selectedCameraID.isEmpty else { return nil }
            let display = NSScreen.screens.first { $0.displayID == CGMainDisplayID() }
            let frame = params.region.map { self.globalRect(for: $0) } ?? display?.frame
            guard let frame, !frame.isEmpty, self.camera.startRecording(to: url) else { return nil }
            let layout = self.bubbleLayout(in: frame)
            return BubbleTake(url: url, captureFrame: frame, layout: layout, start: BubbleTake.now) {
                [camera = self.camera] in
                guard await camera.stopRecording() == url else { return nil }
                return camera.recordingStart
            }
        }

        recorder.onCameraProgress = { [weak self] in self?.model.cameraProgress = $0 }
        recorder.onSavingChanged = { [weak self] saving in
            guard let self, !self.finishingEdit else { return }
            self.model.isSaving = saving
            if !saving, self.quitAfterSave, self.pendingTranscripts == 0 {
                self.quitAfterSave = false
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        recorder.onPhaseChange = { [weak self] phase, message in
            guard let self else { return }
            let previous = self.model.phase
            Log.write("UI phase \(previous) → \(phase) — \(message)")
            if phase == .idle, self.model.isStarting, self.editableSession {
                self.finishEditable(screen: nil)
            }
            self.model.phase = phase
            self.model.isStarting = false
            if phase == .idle {
                self.bubbleMenu.dismiss()
                self.model.captureStalled = false
                if previous != .idle && !self.model.meetingMode {
                    self.model.systemAudioEnabled = self.model.systemAudioDefault
                }
            }
            self.model.statusMessage = message
            self.updateStatusItem(phase: phase)
            self.regionIndicator.setRecording(phase != .idle)
            self.updateElapsedTracking(previous: previous, new: phase)
            self.model.clipCount = self.recorder.clipCount
            self.bubbleWindow.setRecording(phase != .idle)
            self.applyBubbleVisibilityAndLayout()
        }
        recorder.onFinished = { [weak self] url in
            guard let self else { return }
            self.model.lastRecordingURL = url
            self.library.refresh()
            // Show the new recording's preview (Save as MP4 / Share link) in the
            // main window. Switching panes doesn't activate the app or steal focus.
            if self.editableSession {
                self.finishEditable(screen: url)
            } else if let url {
                self.library.selectedURL = url
                self.nav.selection = .library
                if self.model.meetingMode { self.documentMeeting(url) }
            }
            Log.write("onFinished url=\(url?.lastPathComponent ?? "nil") editable=\(self.editableSession) — saved to Library, no popup")
            // No end-of-recording popup: the saved recording simply appears in the
            // Library (and is logged). Editable finishes still open the editor.
        }
        recorder.onCaptureStalled = { [weak self] in
            guard let self else { return }
            self.model.captureStalled = true
            self.bubbleWindow.setStalled(true)
        }

        // Library
        model.openLibrary = { [weak self] in self?.openLibrary() }
        library.onReveal = { url in NSWorkspace.shared.activateFileViewerSelecting([url]) }
        library.onPlay = { url in NSWorkspace.shared.open(url) }
        library.onOpenFolder = { NSWorkspace.shared.open(RecordingsLibrary.outputFolder) }
        library.onOpenLibrary = { [weak self] in self?.openLibrary() }
        library.onSaveToDownloads = { [weak self] url in self?.saveToDownloads(url) }
        model.refreshDevices = { [weak self] in
            self?.reloadDevices()
            self?.refreshCameraAuth()
        }
        model.openCameraSettings = {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                NSWorkspace.shared.open(url)
            }
        }
        model.openMicSettings = {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
        }
        model.openScreenSettings = {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
        library.onTranscribe = { [weak self] url in self?.transcribe(url) }
        library.onImportPicker = { [weak self] in self?.importMediaAndTranscribe() }
        library.onDelete = { [weak self] url in self?.deleteRecording(url) }
        library.refresh()
    }

    private func openLibrary() {
        library.refresh()
        nav.selection = .library
        mainWindow?.present()
    }

    private func saveToDownloads(_ url: URL) {
        if let dest = copyToDownloads(url) {
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        }
    }

    /// Copy any file to ~/Downloads with a unique name. Returns the destination.
    @discardableResult
    private func copyToDownloads(_ url: URL) -> URL? {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var dest = downloads.appendingPathComponent(url.lastPathComponent)
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = downloads.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        do {
            try FileManager.default.copyItem(at: url, to: dest)
            return dest
        } catch {
            Log.write("copyToDownloads failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Write text content to ~/Downloads with a unique name. Returns the destination.
    @discardableResult
    private func writeToDownloads(_ contents: String, baseName: String, ext: String) -> URL? {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        var dest = downloads.appendingPathComponent("\(baseName).\(ext)")
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = downloads.appendingPathComponent("\(baseName) (\(n)).\(ext)")
            n += 1
        }
        do { try contents.write(to: dest, atomically: true, encoding: .utf8); return dest }
        catch {
            infoAlert("Couldn’t save transcript", FriendlyError.describe(error))
            return nil
        }
    }

    // MARK: Transcription — local, on-device speech-to-text

    /// Pick a video/audio file from disk and transcribe it. Shown as a sheet on
    /// the library window so it stays on the current Space (no desktop switch).
    private func importMediaAndTranscribe() {
        showTranscribeSection()
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        // .ogg/.oga/.opus aren't among UTType's built-in statics, so declare them by
        // extension explicitly — AVFoundation on macOS can read Ogg containers
        // (Opus and Vorbis) fine, the file picker just needs to allow them through.
        let oggTypes = ["ogg", "oga", "opus"].compactMap { UTType(filenameExtension: $0) }
        panel.allowedContentTypes = [.audiovisualContent, .audio, .movie, .mpeg4Movie, .mp3, .wav] + oggTypes
        panel.message = "Choose a video or audio file to transcribe"
        panel.prompt = "Transcribe"
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if response == .OK, let url = panel.url { self?.transcribe(url) }
        }
        if let w = mainWindow { panel.beginSheetModal(for: w, completionHandler: done) }
        else { panel.begin(completionHandler: done) }
    }

    @objc private func transcribeFileFromMenu() { importMediaAndTranscribe() }

    private func showTranscribeSection() {
        nav.selection = .transcribe
        mainWindow?.present()
    }

    /// Background meeting jobs leave the user's open Transcribe pane alone.
    private func documentMeeting(_ url: URL) {
        let previous = meetingQueue
        let vocabulary = TranscribeModel.parsedVocabulary(transcribeModel.vocabulary)
        let corrections = transcribeModel.corrections
        library.meetingStatus[url] = "Preparing meeting transcript…"
        pendingTranscripts += 1
        meetingQueue = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer {
                pendingTranscripts -= 1
                if pendingTranscripts == 0 {
                    meetingQueue = nil
                    if quitAfterSave && !recorder.isSaving {
                        quitAfterSave = false
                        NSApp.reply(toApplicationShouldTerminate: true)
                    }
                }
            }
            do {
                guard try await RecordingAssembler.isMeeting(AVURLAsset(url: url)) else {
                    library.meetingStatus[url] = "The two audio sources could not be combined. Check the saved clips in Downloads."
                    return
                }
                let result = try await Transcriber().transcribe(url, vocabulary: vocabulary,
                    progress: { [weak self] value in
                        self?.library.meetingStatus[url] = "Transcribing meeting… \(Int(value * 100))%"
                    })
                guard !result.words.isEmpty else {
                    library.meetingStatus[url] = "No speech detected. Check the audio or retry in Transcribe."
                    return
                }
                let file = try TranscribeModel.saveMeetingTranscript(result, for: url, corrections: corrections)
                library.meetingTranscripts[url] = file
                library.meetingStatus[url] = "Meeting transcript saved in Downloads."
            } catch {
                library.meetingStatus[url] = "Recording saved. Transcript failed. \(FriendlyError.describe(error))"
            }
        }
    }

    /// A single-language retry only applies to this run. New files and meetings always start on Automatic.
    private func transcribe(_ url: URL, locale: Locale? = nil) {
        transcriptionTask?.cancel()
        showTranscribeSection()

        let t = transcribeModel
        // A language retry keeps using the private copy after the drop expires.
        let retained = t.retainedImport?.url == url ? t.retainedImport : nil
        t.reset()
        let runID = t.runID
        t.currentURL = url
        t.retainedImport = retained
        t.fileName = TranscribeModel.mediaName(url)
        let handle: FileHandle?
        do {
            handle = retained == nil ? try TranscriptionImport.openIfTemporary(url) : nil
        } catch {
            t.errorMessage = "Couldn’t open the temporary file. Drop it again or use Choose File."
            t.phase = .failed
            return
        }
        t.selectedLocale = locale
        t.phase = .running

        transcriptionTask = Task { @MainActor [weak self] in
            guard let self, t.runID == runID, !Task.isCancelled else {
                try? handle?.close()
                return
            }
            do {
                if let handle {
                    t.statusText = "Preparing imported audio…"
                    let media = try await TranscriptionImport.prepare(handle, original: url)
                    guard t.runID == runID, !Task.isCancelled else { return }
                    t.retainedImport = media
                    t.currentURL = media.url
                    t.statusText = ""
                }
                guard t.runID == runID, !Task.isCancelled, let input = t.currentURL else { return }
                let result = try await self.transcriber.transcribe(
                    input, locale: locale,
                    vocabulary: TranscribeModel.parsedVocabulary(t.vocabulary),
                    progress: { fraction in
                        if t.runID == runID { t.progress = fraction }
                    }, status: { text in
                        if t.runID == runID { t.statusText = text }
                    })
                guard t.runID == runID, !Task.isCancelled else { return }
                t.rawSubtitles = result.srt
                t.rawTranscript = result.text
                t.rawWords = result.words
                if t.isMeeting {
                    t.voices = result.voices
                    t.setSpeakers(t.currentDocument?.resolvedNames(for: result.voices) ?? MeetingSpeakers())
                } else {
                    t.rebuildTranscript()
                }
                t.onCopy = { [weak self] in
                    guard let self else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(self.transcribeModel.transcript, forType: .string)
                }
                t.onSaveToDownloads = { [weak self] in
                    guard let self else { return }
                    let base = TranscribeModel.mediaName(url)
                    if let txt = self.writeToDownloads(self.transcribeModel.transcript, baseName: base, ext: "txt") {
                        NSWorkspace.shared.activateFileViewerSelecting([txt])
                    }
                }
                t.onSaveSubtitles = { [weak self] in
                    guard let self else { return }
                    let base = TranscribeModel.mediaName(url)
                    if let file = self.writeToDownloads(self.transcribeModel.subtitles, baseName: base, ext: "srt") {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    }
                }
                t.phase = .done
            } catch let e as Transcriber.TranscribeError where e.isCancelled {
                // Superseded by a new run (e.g. re-transcribe) — leave state alone.
            } catch {
                guard t.runID == runID, !Task.isCancelled else { return }
                t.errorMessage = FriendlyError.describe(error)
                t.phase = .failed
            }
        }
    }

    private func deleteRecording(_ url: URL) {
        let document = MeetingDocument(url)
        if (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil {
            document.forget()
        }
        library.refresh()
    }

    private func reloadDevices() {
        model.cameras = Devices.cameras()
        model.mics = Devices.mics()
        if model.selectedCameraID.isEmpty, let first = model.cameras.first {
            model.selectedCameraID = first.id  // triggers camera.selectCamera via didSet
        }
        if !model.isActive && !model.isStarting { autoSelectMic() }
        camera.setMirror(model.mirrorCamera)
        if model.selectedCameraID.isEmpty {
            bubbleWindow?.setCameraActive(false)   // show the "No camera" placeholder
        }
    }

    // MARK: Bubble

    private func bubbleLayout(in frame: CGRect) -> BubbleLayout {
        BubbleTake.layout(frame: bubbleWindow.frame, in: frame,
                          circle: model.bubbleShape == .circle, mirror: model.mirrorCamera)
    }

    private func recordBubbleLayout() {
        guard let take = recorder.currentBubble else { return }
        take.update(bubbleLayout(in: take.captureFrame), at: BubbleTake.now)
    }

    private func applyBubbleVisibilityAndLayout() {
        guard let bubbleWindow else { return }
        // The camera face appears while positioning (armed) and during a recording,
        // never just sitting on screen. It must be visible before the capture filter
        // is built so it's baked in. Snap to the chosen corner only on the FIRST
        // show of a session — after that keep wherever the user dragged it, so
        // pausing/stopping never yanks it back to the corner.
        if shouldShowBubble {
            if !bubbleShown {
                // Snap onto the display that will actually be recorded — for an
                // area recording on a second monitor the bubble must live there,
                // or it simply won't appear in the capture.
                let target: NSScreen? = (model.captureMode == .area)
                    ? NSScreen.screens.first { $0.displayID == model.captureRegion?.displayID }
                    : nil
                bubbleWindow.apply(size: model.bubbleSize,
                                   shape: model.bubbleShape,
                                   corner: model.bubbleCorner,
                                   on: target)
                bubbleShown = true
            }
            bubbleWindow.orderFrontRegardless()
            camera.startIfNeeded()
            Log.write("BUBBLE shown — win=\(bubbleWindow.windowNumber) size=\(model.bubbleSize) camActive=\(!model.selectedCameraID.isEmpty)")
        } else {
            bubbleWindow.orderOut(nil)
            bubbleShown = false
            spaceRefresh?.cancel()
            if !editableSession { camera.stop() } // finishEditable waits for the file first
            Log.write("BUBBLE hidden")
        }
        layoutBubbleAttachments()
    }

    /// Apply a size/shape change to the bubble in place — resizing around its
    /// current center so it never jumps back to a corner mid-session. If the
    /// bubble isn't on screen, the change applies next time it appears.
    private func refreshBubbleSizeShape() {
        guard let bubbleWindow, bubbleShown else { return }
        bubbleWindow.resize(size: model.bubbleSize, shape: model.bubbleShape)
        fitBubbleToArea()
        layoutBubbleAttachments()
    }

    // Stop the current segment before rebinding a camera or changing the screen crop.
    private func changeSource(_ change: @escaping () -> Void) {
        guard !model.isSwitching, !model.isStarting, !model.isSaving else { return }
        guard model.isActive else { change(); return }
        model.isSwitching = true
        Task {
            defer { model.isSwitching = false }
            let running = model.isRecording
            if running { await recorder.pause() }
            guard model.phase == .paused else { return }
            change()
            await applySources(resume: running)
        }
    }

    private func applySources(resume: Bool) async {
        guard model.phase == .paused else { return }
        recordingMicID = model.selectedMicID
        pendingMicRebind = false
        applyBubbleVisibilityAndLayout()
        fitBubbleToArea()
        if shouldShowBubble { await camera.waitUntilRunning() }
        recorder.updateSources(currentParams())
        if resume { await recorder.resume() }
    }

    private func fitBubbleToArea() {
        guard shouldShowBubble else { return }
        let display = NSScreen.screens.first { $0.displayID == CGMainDisplayID() }
        guard let rect = model.captureRegion.flatMap({ globalRect(for: $0) }) ?? display?.visibleFrame else { return }
        let frame = bubbleWindow.frame
        let d = min(model.bubbleSize.diameter, rect.width, rect.height)
        let x = min(max(frame.minX, rect.minX), rect.maxX - d)
        let y = min(max(frame.minY, rect.minY), rect.maxY - d)
        bubbleWindow.setFrame(NSRect(x: x, y: y, width: d, height: d), display: true)
        layoutBubbleAttachments()
        recordBubbleLayout()
    }

    private func showBubbleMenu() {
        guard !model.isStarting, !model.isSaving, !model.isSwitching else { return }
        var items: [BubbleMenuItem] = []
        if !model.meetingMode {
            let cameras = [CaptureDeviceInfo(id: "", name: "No camera")] + model.cameras
            items.append(BubbleMenuItem(title: "Camera", children: cameras.map { device in
                BubbleMenuItem(title: device.name, checked: device.id == (model.bubbleEnabled ? model.selectedCameraID : ""),
                    action: { [weak self] in
                        self?.changeSource { [weak self] in
                            self?.model.chooseCamera(device.id)
                        }
                    })
            }))
        }
        let microphones = [CaptureDeviceInfo(id: "", name: "System default")] + model.mics
        items.append(BubbleMenuItem(title: "Microphone", children: microphones.map { device in
            BubbleMenuItem(title: device.name, checked: device.id == model.selectedMicID, action: { [weak self] in
                self?.changeSource { [weak self] in
                    self?.model.chooseMicrophone(device.id)
                }
            })
        }))
        items.append(BubbleMenuItem(title: "Recording area", children: [
            BubbleMenuItem(title: "Full Screen", checked: model.captureMode == .fullScreen,
                action: { [weak self] in self?.changeSource { [weak self] in self?.model.captureMode = .fullScreen } }),
            BubbleMenuItem(title: "Select area…", checked: model.captureMode == .area,
                action: { [weak self] in self?.pickAreaDuringCapture() })
        ]))
        if !model.meetingMode {
            items.append(BubbleMenuItem(title: "System audio", checked: model.systemAudioEnabled,
                action: { [weak self] in self?.changeSource { [weak self] in self?.model.systemAudioEnabled.toggle() } }))
            items.append(.separator)
            items.append(BubbleMenuItem(title: "Size", children: BubbleSize.allCases.map { size in
                BubbleMenuItem(title: size.label, checked: size == model.bubbleSize,
                    action: { [weak self] in self?.model.bubbleSize = size })
            }))
            items.append(BubbleMenuItem(title: "Shape", children: BubbleShape.allCases.map { shape in
                BubbleMenuItem(title: shape.label, checked: shape == model.bubbleShape,
                    action: { [weak self] in self?.model.bubbleShape = shape })
            }))
            items.append(BubbleMenuItem(title: "Mirror me", checked: model.mirrorCamera,
                action: { [weak self] in self?.model.mirrorCamera.toggle() }))
        }
        items.append(.separator)
        items.append(BubbleMenuItem(title: "Show notes", checked: model.notesVisible,
            action: { [weak self] in self?.model.notesVisible.toggle() }))
        items.append(BubbleMenuItem(title: "Stop & save", action: { [weak self] in self?.finishRecording() }))
        bubbleMenu.show(items, at: NSEvent.mouseLocation)
    }

    private func pickAreaDuringCapture() {
        guard model.isActive, !model.isSwitching else { return }
        let running = model.isRecording
        model.isSwitching = true
        Task {
            if running { await recorder.pause() }
            guard model.phase == .paused else { model.isSwitching = false; return }
            presentAreaSelector { [weak self] in
                guard let self else { return }
                Task {
                    defer { self.model.isSwitching = false }
                    await self.applySources(resume: running)
                }
            }
        }
    }

    // MARK: Area selection

    private func presentAreaSelector(completion: (() -> Void)? = nil) {
        Diagnostics.snapshot("presentAreaSelector")
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            completion?()
            Log.write("presentAreaSelector — BLOCKED, no NSScreen available")
            return
        }
        Log.write("presentAreaSelector — opening on screen \(Int(screen.frame.width))x\(Int(screen.frame.height))")
        areaSelector?.close()
        // Hide the whole Loom UI so it's out of the way (and not in the shot)
        // while you drag out the area — restored when selection finishes.
        setAuxUIHidden(true)
        let selector = AreaSelectorWindow(screen: screen) { [weak self] localRect in
            guard let self else { return }
            defer { self.areaSelector?.close(); self.areaSelector = nil; self.setAuxUIHidden(false); completion?() }
            guard let localRect else {
                Log.write("presentAreaSelector — cancelled (Esc or invalid drag)")
                // Cancelled: fall back to full screen if nothing was chosen before.
                if self.model.captureRegion == nil { self.model.captureMode = .fullScreen }
                return
            }
            Log.write("presentAreaSelector — selected \(Int(localRect.width))x\(Int(localRect.height))")
            // Convert from screen-local bottom-left points to display-local
            // top-left points, which is what SCStreamConfiguration.sourceRect wants.
            let topLeft = CGRect(x: localRect.minX,
                                 y: screen.frame.height - localRect.maxY,
                                 width: localRect.width,
                                 height: localRect.height)
            self.model.captureRegion = CaptureRegion(displayID: screen.displayID, rect: topLeft)
            self.model.captureMode = .area
        }
        areaSelector = selector
        selector.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Show/hide the persistent outline of the selected recording area.
    private func updateRegionIndicator() {
        guard let regionIndicator else { return }
        if !hiddenToDock, areaSelector == nil, model.captureMode == .area, let region = model.captureRegion,
           let frame = globalRect(for: region) {
            regionIndicator.show(at: frame)
        } else {
            regionIndicator.orderOut(nil)
        }
    }

    /// Convert a stored capture region (display-local, top-left points) back to a
    /// global screen rectangle (bottom-left) for placing the outline window.
    private func globalRect(for region: CaptureRegion) -> NSRect? {
        guard let screen = NSScreen.screens.first(where: { $0.displayID == region.displayID })
                ?? NSScreen.main else { return nil }
        let x = screen.frame.minX + region.rect.minX
        let y = screen.frame.minY + (screen.frame.height - region.rect.minY - region.rect.height)
        return NSRect(x: x, y: y, width: region.rect.width, height: region.rect.height)
    }

    // MARK: Recording

    private func currentParams() -> SegmentParams {
        // Retain the window ID for devices without a separate movie output.
        recorder.bubbleWindowNumber = model.bubbleEnabled && !model.selectedCameraID.isEmpty ? bubbleWindow.windowNumber : nil
        return SegmentParams(
            micID: model.selectedMicID,
            systemAudio: model.systemAudioEnabled,
            bubbleEnabled: model.bubbleEnabled,
            region: model.captureMode == .area ? model.captureRegion : nil,
            quality: model.quality,
            editable: editableSession,
            captureMic: micUsable(), meeting: model.meetingMode)
    }

    /// Mic access: ask if never asked; if denied, record without the mic and
    /// say so (instead of failing or silently producing a voiceless video).
    private func micUsable() -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in Task { @MainActor in self.refreshCameraAuth() } }
            return true   // SCK asks too; if the user declines, the track is just silent
        default:
            model.micAccessDenied = true
            Log.write("recording without microphone — mic access denied")
            return false
        }
    }

    /// Show the camera bubble so the user can position it before recording starts.
    /// With no bubble (disabled / meeting mode) there's nothing to position, so
    /// begin immediately.
    private func armRecording() {
        guard recorder.canStart, !model.isSaving, !model.isStarting, !model.armed else { return }
        guard ensureScreenPermission() else { return }   // fail here, not after positioning
        if model.captureMode == .area && model.captureRegion == nil {
            model.statusMessage = "Select an area first"
            presentAreaSelector()
            return
        }
        guard model.bubbleEnabled, !model.meetingMode else { beginRecording(); return }
        model.armed = true
        model.statusMessage = "Drag the camera into place, then Start"
        applyBubbleVisibilityAndLayout()
    }

    private func cancelArm() {
        guard model.armed else { return }
        Log.write("ACTION cancelArm")
        model.armed = false
        model.statusMessage = "Ready"
        applyBubbleVisibilityAndLayout()
    }

    /// True if we may capture the screen; otherwise explains how to fix it and
    /// prompts the system dialog. Pre-flighting here (not just at launch) catches
    /// permission revoked while the app was running — which used to surface as a
    /// cryptic "-3801" only after the user thought they were recording.
    private func ensureScreenPermission() -> Bool {
        if CGPreflightScreenCaptureAccess() { model.screenAccessMissing = false; return true }
        CGRequestScreenCaptureAccess()
        model.screenAccessMissing = true
        model.statusMessage = "Screen Recording is off for Mango Loom — turn it on in System Settings ▸ Privacy & Security ▸ Screen Recording, then quit and reopen Mango Loom."
        Log.write("recording blocked — screen-recording permission missing")
        return false
    }

    private func beginRecording() {
        guard recorder.canStart, !model.isSaving, !model.isStarting, areaSelector == nil else { return }
        guard ensureScreenPermission() else { return }
        Log.write("beginRecording — mode=\(model.captureMode) bubble=\(model.bubbleEnabled) meeting=\(model.meetingMode) editable=\(model.editableMode) cam=[\(model.selectedCameraID)] mic=[\(model.selectedMicID)] sysAudio=\(model.systemAudioEnabled)")
        Diagnostics.snapshot("beginRecording")
        if model.captureMode == .area && model.captureRegion == nil {
            model.statusMessage = "Select an area first"
            presentAreaSelector()
            return
        }
        // Check BEFORE touching armed/isStarting: doing it only inside
        // recorder.start() let the camera bubble flash open (revealed for the
        // capture filter) and immediately close again (isStarting reset false
        // on the failure callback) on every blocked attempt.
        if let diskMessage = RecordingController.lowDiskStartMessage() {
            model.statusMessage = diskMessage
            return
        }
        // Editable mode needs a camera (recorded separately).
        model.bubbleSize = .medium
        model.bubbleShape = .circle
        editableSession = model.shouldRecordEditable
        bubbleControls.setEditable(editableSession)
        recordingMicID = model.selectedMicID
        pendingMicRebind = false
        model.isStarting = true
        regionIndicator.setRecording(true)
        model.armed = false
        model.statusMessage = "Preparing…"
        applyBubbleVisibilityAndLayout()   // reveal the camera face so the capture filter includes it
        fitBubbleToArea()
        let params = currentParams()
        if editableSession {
            let cam = FileManager.default.temporaryDirectory
                .appendingPathComponent("MangoLoomCam-\(UUID().uuidString).mov")
            editableCamURL = cam
            camera.startRecording(to: cam)
        }
        Task {
            if shouldShowBubble { await camera.waitUntilRunning() }
            await recorder.start(params)
        }
    }

    private func pauseRecording() {
        guard model.phase == .recording, !editableSession else { return }   // editable = single take
        Log.write("ACTION pause")
        Task { await recorder.pause() }
    }

    private func resumeRecording() {
        guard model.phase == .paused, !model.isSwitching else { return }
        Log.write("ACTION resume (next clip)")
        recorder.bubbleWindowNumber = model.bubbleEnabled && !model.selectedCameraID.isEmpty ? bubbleWindow.windowNumber : nil
        Task { await recorder.resume() }
    }

    private func finishRecording() {
        guard model.phase != .idle else { Log.write("finishRecording ignored — already idle"); return }
        areaSelector?.close()
        areaSelector = nil
        model.isSwitching = false
        Log.write("finishRecording — phase=\(model.phase) editable=\(editableSession) clips=\(recorder.clipCount)")
        Task { await recorder.finish() }
    }

    /// Called for manual stops and automatic saves after a capture interruption.
    private func finishEditable(screen: URL?) {
        guard editableSession, !finishingEdit else { return }
        finishingEdit = true
        model.isSaving = true
        Task {
            defer {
                finishingEdit = false
                model.isSaving = false
                editableSession = false
                editableCamURL = nil
                bubbleControls.setEditable(false)
            }
            let cam = await camera.stopRecording()
            camera.stop()
            guard let screen else { return }
            guard let cam, cam == editableCamURL, await RecordingController.validate(cam).ok else {
                infoAlert("Couldn’t open editor", "The camera recording was unavailable. Your screen recording is in the Library.")
                return
            }
            let dur = (try? await AVURLAsset(url: screen).load(.duration))?.seconds ?? 0
            if let ref = Projects.create(screen: screen, camera: cam, duration: dur,
                                         keyframes: [Keyframe(t: 0, layout: initialLayout())],
                                         name: "Mango Loom \(timestamp())") {
                try? FileManager.default.removeItem(at: cam)
                library.refresh()
                openEditor(project: ref)
            } else {
                infoAlert("Couldn’t open editor", "Couldn’t save the project. Your screen recording is in the Library.")
            }
        }
    }

    // MARK: Editor

    private func openEditor(project: ProjectRef) {
        let data = Projects.load(project)
        let win = EditorWindow(screenURL: project.screenURL, cameraURL: project.cameraURL,
                               keyframes: data.keyframes)
        win.onSave = { [weak self] keyframes in
            do {
                try Projects.save(project, data: EditProjectData(keyframes: keyframes, duration: data.duration))
                self?.library.refresh()
            } catch {
                self?.infoAlert("Couldn’t save edits", FriendlyError.describe(error))
            }
        }
        win.onExport = { [weak self, weak win] keyframes in
            guard let self else { return }
            guard !self.exportingEdit else {
                win?.exportFinished()
                self.infoAlert("Export in progress", "Wait for the current export to finish, then try again.")
                return
            }
            self.exportingEdit = true
            self.showUpdateHUD("Exporting…")
            Task {
                defer { self.exportingEdit = false }
                let out = RecordingController.unusedURL(RecordingsLibrary.outputFolder
                    .appendingPathComponent("Mango Loom \(self.timestamp()) (edited).mov"))
                do {
                    try await PiPExporter.export(screen: project.screenURL, camera: project.cameraURL,
                                                 keyframes: keyframes, to: out)
                    self.hideHUD()
                    self.library.refresh()
                    win?.exportFinished()
                    self.savedPanel.present(for: out)
                } catch {
                    self.hideHUD()
                    win?.exportFinished()
                    self.infoAlert("Export failed", FriendlyError.describe(error))
                }
            }
        }
        editorWindow = win
        win.present()
    }

    private func initialLayout() -> BubbleLayout {
        let diameter: CGFloat = model.bubbleSize == .small ? 0.14 : (model.bubbleSize == .large ? 0.24 : 0.18)
        let cx: CGFloat, cy: CGFloat
        switch model.bubbleCorner {
        case .bottomRight: (cx, cy) = (0.84, 0.82)
        case .bottomLeft:  (cx, cy) = (0.16, 0.82)
        case .topRight:    (cx, cy) = (0.84, 0.18)
        case .topLeft:     (cx, cy) = (0.16, 0.18)
        }
        return BubbleLayout(centerX: cx, centerY: cy, diameter: diameter,
                            cornerRatio: model.bubbleShape == .circle ? 0.5 : 0.2,
                            mirrored: model.mirrorCamera)
    }

    private func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f.string(from: Date())
    }

    private func hideHUD() { updateHUD?.orderOut(nil) }

    /// Re-record the last clip in place (replaces it; earlier clips stay).
    private func retakeRecording() {
        guard model.phase == .paused, !model.isSwitching else { return }
        Log.write("ACTION retake — recording replacement")
        recorder.bubbleWindowNumber = model.bubbleEnabled && !model.selectedCameraID.isEmpty ? bubbleWindow.windowNumber : nil
        Task { await recorder.retakeLast() }
    }

    private func discardAllRecording() {
        Log.write("ACTION discard all")
        Task { await recorder.discard() }
    }

    // MARK: Elapsed timer — sum of kept clips, pauses excluded

    private var totalClipTime: TimeInterval { clipDurations.reduce(0, +) }

    private func updateElapsedTracking(previous: RecordingPhase, new: RecordingPhase) {
        switch new {
        case .recording:
            guard previous != .recording else { return }
            if previous == .idle { clipDurations = [] }
            replacedDuration = recorder.replacingLast ? clipDurations.popLast() : nil
            segmentStart = Date()
            startTimer()
        case .paused:
            if let start = segmentStart {
                let elapsed = Date().timeIntervalSince(start)
                clipDurations.append(recorder.rejectedRetake ? (replacedDuration ?? 0) : elapsed)
            }
            replacedDuration = nil
            segmentStart = nil
            stopTimer()
            model.elapsed = totalClipTime
        case .idle:
            stopTimer()
            segmentStart = nil
            clipDurations = []
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let running = self.segmentStart.map { Date().timeIntervalSince($0) } ?? 0
                self.model.elapsed = self.totalClipTime + running
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: Permissions

    /// Reflect macOS camera authorization into the model so the panel can explain
    /// an empty camera list (a denied app sees no cameras at all, iPhone included).
    private func refreshCameraAuth() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        model.cameraAccessDenied = (status == .denied || status == .restricted)
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        model.micAccessDenied = (mic == .denied || mic == .restricted)
        model.screenAccessMissing = !CGPreflightScreenCaptureAccess()
    }

    private func requestPermissions() {
        refreshCameraAuth()
        AVCaptureDevice.requestAccess(for: .video) { granted in
            Task { @MainActor in self.refreshCameraAuth() }
            guard granted else { return }
            // Re-enumerate (names resolve post-authorization) and rebind the
            // input so frames start flowing into the bubble immediately.
            Task { @MainActor in
                self.reloadDevices()
                self.bubbleWindow.setCameraActive(self.camera.selectCamera(id: self.model.selectedCameraID))
            }
        }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in self.refreshCameraAuth() }
            guard granted else { return }
            Task { @MainActor in self.model.mics = Devices.mics() }
        }
        // Prompt for screen recording early so the first record is smooth.
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
        }
    }

}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            ?? CGMainDisplayID()
    }
}
