import AppKit
import SwiftUI

/// Titled, floating window that shows the recordings library.
final class LibraryWindow: NSPanel {
    init(model: LibraryModel) {
        let hosting = NSHostingController(rootView: LibraryView(model: model))
        super.init(contentRect: NSRect(x: 0, y: 0, width: 480, height: 580),
                   styleMask: [.titled, .closable, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "Mango Loom — Recordings"
        contentViewController = hosting
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        center()
    }

    override var canBecomeKey: Bool { true }

    func present() {
        center()
        makeKeyAndOrderFront(nil)
        orderFrontRegardless()
    }
}

/// Borderless rounded panel shown after a recording finishes.
final class SavedPanel: NSPanel {
    private let library: LibraryModel
    private var hosting: NSHostingController<RecordingSavedView>?

    init(library: LibraryModel) {
        self.library = library
        super.init(contentRect: NSRect(x: 0, y: 0, width: 340, height: 420),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        // High enough to appear over another app's full-screen space, so stopping a
        // recording there shows the card in place instead of yanking the user back
        // to the desktop space.
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    }

    override var canBecomeKey: Bool { false }

    func present(for url: URL) {
        let view = RecordingSavedView(library: library, url: url) { [weak self] in
            self?.orderOut(nil)
        }
        let hc = NSHostingController(rootView: view)
        hc.sizingOptions = [.preferredContentSize]
        contentViewController = hc
        hosting = hc
        layoutIfNeeded()
        if let screen = NSScreen.main {
            let size = contentView?.fittingSize ?? NSSize(width: 340, height: 420)
            setContentSize(size)
            let v = screen.visibleFrame
            // Centered, clear of the camera bubble's corner.
            setFrameOrigin(NSPoint(x: v.midX - size.width / 2, y: v.midY - size.height / 2))
        }
        orderFrontRegardless()
    }
}
