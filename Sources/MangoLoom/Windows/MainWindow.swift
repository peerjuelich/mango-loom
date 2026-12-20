import AppKit
import SwiftUI

/// The real, standard application window — a sidebar app (Record / Library /
/// Transcribe / Projects / Settings). Unlike the old floating panels this is a
/// normal titled window with a Dock icon and a place in Mission Control.
final class MainWindow: NSWindow {
    init(model: AppModel, library: LibraryModel, transcribe: TranscribeModel, nav: NavModel,
         saver: MP4SaveController, share: ShareCoordinator) {
        let root = RootView(model: model, library: library, transcribe: transcribe, nav: nav, saver: saver, share: share)
        let hosting = NSHostingController(rootView: root)
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        contentViewController = hosting
        title = "Mango Loom"
        isReleasedWhenClosed = false
        minSize = NSSize(width: 760, height: 500)
        setFrameAutosaveName("MangoLoomMainWindow")
        if frame.width < 760 { setContentSize(NSSize(width: 900, height: 620)) }
        center()
    }

    /// Bring the window to the front and focus the app (correct for a normal app).
    func present() {
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
