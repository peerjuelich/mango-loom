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
    private var presenterCamera: PresenterCameraWindow!
    private var teleprompter: TeleprompterWindow!
    private var presenterControls: PresenterControlsWindow!
    private var presenterSession = false     // a full-screen presenter recording is active
    private var notesWindow: NotesWindow!
    private var regionIndicator: RegionIndicatorWindow!
    private var savedPanel: SavedPanel!
    private let transcriber = Transcriber()
    private var transcriptPanel: TranscriptPanel?
    private var transcriptionTask: Task<Void, Never>?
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
        let savedID = UserDefaults.standard.string(forKey: "transcribeLocaleID") ?? Locale.current.identifier
        transcribeModel.selectedLocale = Self.matchLocale(savedID, in: transcribeModel.availableLocales)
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

    /// Resolve a locale identifier to an actual member of `list` (matching by
    /// BCP-47, e.g. "en_US" → "en-US"), so the language picker always shows the
    /// selection instead of appearing blank.
    private static func matchLocale(_ id: String, in list: [Locale]) -> Locale {
        let want = Locale(identifier: id).identifier(.bcp47)
        if let m = list.first(where: { $0.identifier(.bcp47) == want }) { return m }
        let lang = Locale(identifier: id).language.languageCode?.identifier
        if let lang, let m = list.first(where: { $0.language.languageCode?.identifier == lang }) { return m }
        return list.first(where: { $0.language.languageCode?.identifier == "en" }) ?? list.first ?? Locale(identifier: id)
    }

    // MARK: Updates

    private var updateHUD: NSPanel?
    private weak var hudLabel: NSTextField?

    private func wireUpdater() {
        updater.canInstall = { [weak self] in
            guard let self else { return false }
            return self.recorder.canStart && !self.model.isStarting && !self.model.isSaving &&
                !self.share.hasActiveUploads && !self.mp4Saver.isExporting &&
                self.transcribeModel.phase != .running && !self.exportingEdit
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
        if model.phase == .idle { autoSelectMic() }

        guard model.phase != .idle, !recordingMicID.isEmpty else { return }
        let present = model.mics.contains { $0.id == recordingMicID }

        // With the mic captured separately it's pinned to its device and immune
        // to other devices coming/going — only flag a warning if OUR mic dropped.
        if recorder.usesSeparateMic {
            return   // mic is pinned to its own device; other devices coming/going don't matter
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
        guard recorder.isSaving, !editableSession else { return .terminateNow }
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

        // Presenter mode: full-screen camera + hidden teleprompter + control bar.
        presenterCamera = PresenterCameraWindow(session: camera.session)
        teleprompter = TeleprompterWindow()
        teleprompter.onFinished = { [weak self] in
            self?.model.teleprompterRunning = false
            self?.presenterControls.setRunning(false)
        }
        presenterControls = PresenterControlsWindow(
            onPlay:    { [weak self] in self?.teleprompterPlayPause() },
            onRestart: { [weak self] in self?.teleprompter.restart() },
            onSwap:    { [weak self] in self?.togglePresenterView() },
            onStop:    { [weak self] in self?.finishRecording() })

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
            bubbleControls.setFrame(
                NSRect(x: bf.midX - cs.width / 2, y: bf.minY + 18,
                       width: cs.width, height: cs.height),
                display: true)
            setPillShown(true)
        } else {
            setPillShown(false)
        }
    }

    private var shouldShowBubble: Bool {
        model.wantsCameraBubble && !presenterSession && !hiddenToDock && areaSelector == nil
    }

    // Keep the exact window admitted by ScreenCaptureKit and the user's drag position.
    // AppKit can finish rearranging windows after the workspace notification.
    @objc private func workspaceChanged(_ notification: Notification) {
        spaceRefresh?.cancel()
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
            if model.notesVisible { notesWindow?.orderFront(nil) }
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
        case .idle:      if model.armed { beginRecording() } else { armRecording() }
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
            self?.presenterCamera?.setMirror(on)   // both preview layers, live
        }
        model.onBubbleEnabledChange = { [weak self] _ in self?.applyBubbleVisibilityAndLayout() }
        model.onBubbleLayoutChange = { [weak self] in self?.refreshBubbleSizeShape() }
        model.onNotesVisibleChange = { [weak self] visible in
            guard let self else { return }
            if visible { self.notesWindow.orderFront(nil) } else { self.notesWindow.orderOut(nil) }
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
        model.requestStartPresenter = { [weak self] in self?.beginPresenterRecording() }
        model.requestTogglePresenterView = { [weak self] in self?.togglePresenterView() }
        model.requestTeleprompterPlayPause = { [weak self] in self?.teleprompterPlayPause() }
        model.requestTeleprompterRestart = { [weak self] in self?.teleprompter.restart() }
        model.onTeleprompterSettingChange = { [weak self] in
            guard let self else { return }
            teleprompter.setFontSize(CGFloat(model.teleprompterFontSize))
            teleprompter.setSpeed(model.teleprompterSpeed)
        }
        model.revealLastRecording = { [weak self] in
            if let url = self?.model.lastRecordingURL {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }

        recorder.startBubble = { [weak self] url, params in
            guard let self, !self.presenterSession, !self.editableSession,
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
            if !saving, self.quitAfterSave {
                self.quitAfterSave = false
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        recorder.onPhaseChange = { [weak self] phase, message in
            guard let self else { return }
            let previous = self.model.phase
            Log.write("UI phase \(previous) → \(phase) — \(message) [presenter=\(self.presenterSession)]")
            if phase == .idle, self.model.isStarting, self.editableSession {
                self.finishEditable(screen: nil)
            }
            self.model.phase = phase
            self.model.isStarting = false
            if phase == .idle { self.model.captureStalled = false }
            self.model.statusMessage = message
            self.updateStatusItem(phase: phase)
            self.regionIndicator.setRecording(phase != .idle)
            self.updateElapsedTracking(previous: previous, new: phase)
            self.model.clipCount = self.recorder.clipCount
            if self.presenterSession {
                if phase == .idle { self.endPresenterUI() }   // finished → tear down full-screen UI
            } else {
                self.bubbleWindow.setRecording(phase != .idle)   // red for the whole session (incl. paused)
                self.applyBubbleVisibilityAndLayout()   // face appears while recording, hides when idle
            }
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
        library.onEditProject = { [weak self] ref in self?.openEditor(project: ref) }
        library.onDeleteProject = { [weak self] ref in
            Projects.delete(ref)
            self?.library.refresh()
        }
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

    private func transcribe(_ url: URL) {
        let saved = UserDefaults.standard.string(forKey: "transcribeLocaleID")
        transcribe(url, locale: Locale(identifier: saved ?? Locale.current.identifier))
    }

    /// Transcribe `url` in a specific spoken language, driving the inline
    /// Transcribe section of the main window. The language is remembered so the
    /// next run defaults to it; the section's picker lets the user switch language
    /// and re-transcribe (the cure for wrong-language garbage output).
    private func transcribe(_ url: URL, locale rawLocale: Locale) {
        let locale = Self.matchLocale(rawLocale.identifier, in: transcribeModel.availableLocales)
        transcriptionTask?.cancel()
        UserDefaults.standard.set(locale.identifier, forKey: "transcribeLocaleID")
        showTranscribeSection()

        let t = transcribeModel
        t.reset()
        let runID = t.runID
        t.currentURL = url
        t.fileName = url.deletingPathExtension().lastPathComponent
        t.selectedLocale = locale
        t.phase = .running

        transcriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await self.transcriber.transcribe(
                    url, locale: locale,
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
                t.rebuildTranscript()
                t.onCopy = { [weak self] in
                    guard let self else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(self.transcribeModel.transcript, forType: .string)
                }
                t.onSaveToDownloads = { [weak self] in
                    guard let self else { return }
                    let base = url.deletingPathExtension().lastPathComponent
                    if let txt = self.writeToDownloads(self.transcribeModel.transcript, baseName: base, ext: "txt") {
                        NSWorkspace.shared.activateFileViewerSelecting([txt])
                    }
                }
                t.onSaveSubtitles = { [weak self] in
                    guard let self else { return }
                    let base = url.deletingPathExtension().lastPathComponent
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
        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        library.refresh()
    }

    private func reloadDevices() {
        model.cameras = Devices.cameras()
        model.mics = Devices.mics()
        if model.selectedCameraID.isEmpty, let first = model.cameras.first {
            model.selectedCameraID = first.id  // triggers camera.selectCamera via didSet
        }
        autoSelectMic()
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
        if presenterSession {   // presenter mode drives its own full-screen windows
            bubbleWindow.orderOut(nil)
            bubbleControls?.orderOut(nil)
            return
        }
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
        layoutBubbleAttachments()
    }

    /// The camera's options menu — opened by the ⋯ button on the bubble.
    private func showBubbleMenu() {
        Log.write("BUBBLE menu opened (click registered)")
        var items: [BubbleMenuItem] = []
        items.append(BubbleMenuItem(title: "Mirror me", checked: model.mirrorCamera,
                                    action: { [weak self] in self?.model.mirrorCamera.toggle() }))
        let cams: [(String, String)] = [("No camera", "")] + model.cameras.map { ($0.name, $0.id) }
        items.append(BubbleMenuItem(title: "Camera", children: cams.map { pair in
            BubbleMenuItem(title: pair.0, checked: pair.1 == model.selectedCameraID,
                           action: { [weak self] in self?.model.selectedCameraID = pair.1 })
        }))
        items.append(BubbleMenuItem(title: "Size", children: BubbleSize.allCases.map { s in
            BubbleMenuItem(title: s.label, checked: s == model.bubbleSize,
                           action: { [weak self] in self?.model.bubbleSize = s })
        }))
        items.append(BubbleMenuItem(title: "Shape", children: BubbleShape.allCases.map { sh in
            BubbleMenuItem(title: sh.label, checked: sh == model.bubbleShape,
                           action: { [weak self] in self?.model.bubbleShape = sh })
        }))
        items.append(.separator)
        items.append(BubbleMenuItem(title: "Recording Area", children: [
            BubbleMenuItem(title: "Full Screen", checked: model.captureMode == .fullScreen,
                           action: { [weak self] in self?.model.captureMode = .fullScreen }),
            BubbleMenuItem(title: "Select Area…", checked: model.captureMode == .area,
                           action: { [weak self] in self?.model.captureMode = .area; self?.presentAreaSelector() }),
        ]))
        items.append(BubbleMenuItem(title: "Show Notes Overlay", checked: model.notesVisible,
                                    action: { [weak self] in self?.model.notesVisible.toggle() }))
        items.append(BubbleMenuItem(title: "Capture System Audio", checked: model.systemAudioEnabled,
                                    action: { [weak self] in self?.model.systemAudioEnabled.toggle() }))
        items.append(.separator)
        if model.armed {
            items.append(BubbleMenuItem(title: "Cancel", action: { [weak self] in self?.cancelArm() }))
        } else if model.phase != .idle {
            items.append(BubbleMenuItem(title: "Finish & Save", action: { [weak self] in self?.finishRecording() }))
        }
        bubbleMenu.show(items, at: NSEvent.mouseLocation)
    }

    // MARK: Area selection

    private func presentAreaSelector() {
        Diagnostics.snapshot("presentAreaSelector")
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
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
            defer { self.areaSelector?.close(); self.areaSelector = nil; self.setAuxUIHidden(false) }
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
        recorder.bubbleWindowNumber = model.bubbleEnabled ? bubbleWindow.windowNumber : nil
        return SegmentParams(
            micID: model.selectedMicID,
            systemAudio: model.systemAudioEnabled,
            bubbleEnabled: model.bubbleEnabled,
            region: model.captureMode == .area ? model.captureRegion : nil,
            quality: model.quality,
            editable: editableSession,
            captureMic: micUsable())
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
        guard recorder.canStart, !model.isSaving, !model.isStarting else { return }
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
        editableSession = model.shouldRecordEditable
        bubbleControls.setEditable(editableSession)
        recordingMicID = model.selectedMicID
        pendingMicRebind = false
        model.isStarting = true
        regionIndicator.setRecording(true)
        model.armed = false
        model.statusMessage = "Preparing…"
        applyBubbleVisibilityAndLayout()   // reveal the camera face so the capture filter includes it
        let params = currentParams()
        if editableSession {
            let cam = FileManager.default.temporaryDirectory
                .appendingPathComponent("MangoLoomCam-\(UUID().uuidString).mov")
            editableCamURL = cam
            camera.startRecording(to: cam)
        }
        Task { await recorder.start(params) }
    }

    // MARK: Presenter mode

    private func beginPresenterRecording() {
        guard recorder.canStart, !model.isSaving, !model.isStarting else { return }
        guard ensureScreenPermission() else { return }
        guard !model.selectedCameraID.isEmpty else {
            model.statusMessage = "Pick a camera for presenter mode"
            Log.write("PRESENTER begin BLOCKED — no camera selected")
            return
        }
        if let diskMessage = RecordingController.lowDiskStartMessage() {
            model.statusMessage = diskMessage
            return
        }
        Log.write("PRESENTER begin — cam=[\(model.selectedCameraID)] mic=[\(model.selectedMicID)] scriptChars=\(model.presenterScript.count) sysAudio=\(model.systemAudioEnabled)")
        Diagnostics.snapshot("beginPresenterRecording")
        presenterSession = true
        editableSession = false
        recordingMicID = model.selectedMicID
        pendingMicRebind = false
        model.isStarting = true
        regionIndicator.setRecording(true)
        model.armed = false
        model.presenterShowingScreen = false
        model.teleprompterRunning = false
        model.statusMessage = "Preparing…"

        let screen = NSScreen.main

        // Corner bubble out of the way — presenter mode has its own windows.
        bubbleWindow.orderOut(nil)
        bubbleControls.orderOut(nil)

        // Full-screen face.
        camera.startIfNeeded()
        presenterCamera.setMirror(model.mirrorCamera)
        presenterCamera.setCameraActive(true)
        presenterCamera.cover(screen)
        presenterCamera.orderFrontRegardless()

        // Hidden teleprompter (an app window → excluded from the capture).
        teleprompter.setFontSize(CGFloat(model.teleprompterFontSize))
        teleprompter.setSpeed(model.teleprompterSpeed)
        teleprompter.setScript(model.presenterScript)
        teleprompter.restart()
        teleprompter.place(on: screen)
        teleprompter.orderFrontRegardless()

        // Control bar (also excluded from capture).
        presenterControls.setRunning(false)
        presenterControls.setShowingScreen(false)
        presenterControls.place(on: screen)
        presenterControls.orderFrontRegardless()

        // Re-admit the full-screen camera window into the capture, like the bubble.
        recorder.bubbleWindowNumber = presenterCamera.windowNumber
        Log.write("PRESENTER windows up — cameraWin=\(presenterCamera.windowNumber) teleprompterWin=\(teleprompter.windowNumber) controlsWin=\(presenterControls.windowNumber)")

        let params = SegmentParams(
            micID: model.selectedMicID,
            systemAudio: model.systemAudioEnabled,
            bubbleEnabled: true,       // re-admit the presenter camera window
            region: nil,               // always full screen
            quality: model.quality,
            editable: false,
            captureMic: micUsable())
        Task { await recorder.start(params) }
    }

    /// Flip between "your face fills the frame" and "your screen shows" mid-recording.
    private func togglePresenterView() {
        guard presenterSession else { return }
        model.presenterShowingScreen.toggle()
        Log.write("PRESENTER toggle view → showingScreen=\(model.presenterShowingScreen)")
        if model.presenterShowingScreen {
            presenterCamera.orderOut(nil)           // reveal the desktop underneath
        } else {
            presenterCamera.orderFrontRegardless()  // face again
        }
        teleprompter.orderFrontRegardless()         // keep reader + controls on top
        presenterControls.setShowingScreen(model.presenterShowingScreen)
        presenterControls.orderFrontRegardless()
    }

    private func teleprompterPlayPause() {
        if teleprompter.isRunning { teleprompter.pause() } else { teleprompter.play() }
        model.teleprompterRunning = teleprompter.isRunning
        presenterControls.setRunning(teleprompter.isRunning)
        Log.write("TELEPROMPTER \(teleprompter.isRunning ? "play" : "pause")")
    }

    private func endPresenterUI() {
        Log.write("PRESENTER end — tearing down full-screen UI")
        presenterSession = false
        teleprompter.pause()
        model.teleprompterRunning = false
        model.presenterShowingScreen = false
        presenterCamera.orderOut(nil)
        teleprompter.orderOut(nil)
        presenterControls.orderOut(nil)
        camera.stop()   // release the camera device when the session ends
    }

    private func pauseRecording() {
        guard model.phase == .recording, !editableSession else { return }   // editable = single take
        Log.write("ACTION pause")
        Task { await recorder.pause() }
    }

    private func resumeRecording() {
        guard model.phase == .paused else { return }
        Log.write("ACTION resume (next clip)")
        recorder.bubbleWindowNumber = model.bubbleEnabled ? bubbleWindow.windowNumber : nil
        Task { await recorder.resume() }
    }

    private func finishRecording() {
        guard model.phase != .idle else { Log.write("finishRecording ignored — already idle"); return }
        Log.write("finishRecording — phase=\(model.phase) editable=\(editableSession) presenter=\(presenterSession) clips=\(recorder.clipCount)")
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
        guard model.phase == .paused else { return }
        Log.write("ACTION retake — recording replacement")
        recorder.bubbleWindowNumber = model.bubbleEnabled ? bubbleWindow.windowNumber : nil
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
