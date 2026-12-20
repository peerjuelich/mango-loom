import AppKit

/// A small circular button drawn in its own window so it can sit on top of the
/// camera bubble while staying out of the recording (it belongs to our app and
/// is excluded by the capture filter). Tapping it toggles the settings popup.
final class ToggleIconView: NSView {
    var onToggle: (() -> Void)?
    var isOpen = false { didSet { needsDisplay = true } }

    private var icon: NSImage? {
        let name = isOpen ? "xmark" : "slider.horizontal.3"
        var cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .bold)
        cfg = cfg.applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        return NSImage(systemSymbolName: name, accessibilityDescription: "Settings")?
            .withSymbolConfiguration(cfg)
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func draw(_ dirtyRect: NSRect) {
        let d = min(bounds.width, bounds.height) - 4
        let circle = NSRect(x: (bounds.width - d) / 2, y: (bounds.height - d) / 2, width: d, height: d)
        NSColor.black.withAlphaComponent(0.6).setFill()
        let path = NSBezierPath(ovalIn: circle)
        path.fill()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        path.lineWidth = 1.5
        path.stroke()
        if let icon {
            let s: CGFloat = 15
            icon.draw(in: NSRect(x: bounds.midX - s / 2, y: bounds.midY - s / 2, width: s, height: s))
        }
    }

    override func mouseDown(with event: NSEvent) { onToggle?() }
}

final class BubbleToggleWindow: NSPanel {
    private let iconView = ToggleIconView()

    init(onToggle: @escaping () -> Void) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 32, height: 32),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)  // above the bubble
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        iconView.onToggle = onToggle
        contentView = iconView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setOpen(_ open: Bool) { iconView.isOpen = open }
}
