import AppKit
import SwiftUI

/// Borderless, floating panel that hosts the transcription progress / result.
/// Nonactivating + all-spaces so it never yanks the user to another desktop.
final class TranscriptPanel: NSPanel {
    init(model: TranscriptionModel) {
        let hc = NSHostingController(rootView: TranscriptView(model: model))
        hc.sizingOptions = [.preferredContentSize]
        super.init(contentRect: NSRect(x: 0, y: 0, width: 440, height: 300),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentViewController = hc
    }

    override var canBecomeKey: Bool { true }

    func present() {
        layoutIfNeeded()
        let size = contentView?.fittingSize ?? NSSize(width: 440, height: 300)
        setContentSize(size)
        if let screen = NSScreen.main {
            let v = screen.visibleFrame
            setFrameOrigin(NSPoint(x: v.midX - size.width / 2, y: v.midY - size.height / 2))
        }
        orderFrontRegardless()
    }
}
