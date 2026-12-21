import AppKit

/// Draws a dashed accent border marking the selected capture region.
final class RegionIndicatorView: NSView {
    var recording = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let stroke = recording ? NSColor.systemRed : NSColor.controlAccentColor
        let inset = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath(rect: inset)
        path.lineWidth = 3
        path.setLineDash([9, 6], count: 2, phase: 0)
        stroke.setStroke()
        path.stroke()

        // Small corner badge so it clearly reads as "selected".
        let label = "Recording area"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let size = label.size(withAttributes: attrs)
        let pad: CGFloat = 5
        let badge = NSRect(x: inset.minX,
                           y: inset.maxY - size.height - pad * 2,
                           width: size.width + pad * 2,
                           height: size.height + pad * 2)
        // Leave the corner clear for the close button on narrow selections.
        if badge.minY > inset.minY, badge.maxX < inset.maxX - (recording ? 0 : 36) {
            stroke.setFill()
            NSBezierPath(roundedRect: badge, xRadius: 4, yRadius: 4).fill()
            label.draw(at: NSPoint(x: badge.minX + pad, y: badge.minY + pad), withAttributes: attrs)
        }
    }
}

private final class AreaCloseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// Transparent, click-through, always-on-top overlay that outlines the selected
/// recording area. Belongs to our app, so ScreenCaptureKit excludes it from the
/// recording — visible to the user only.
final class RegionIndicatorWindow: NSPanel {
    private let view = RegionIndicatorView()

    // A small, separate panel keeps all clicks outside the button going to the
    // underlying app, including when Mango Loom is in the background.
    private let closePanel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
    private let onDismiss: () -> Void
    let closeButton: NSButton = AreaCloseButton()

    init(onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        super.init(contentRect: .zero,
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: false)
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true     // never blocks clicks into the captured area
        hidesOnDeactivate = false
        collectionBehavior = .recordingOverlay
        contentView = view

        closePanel.level = .floating
        closePanel.becomesKeyOnlyIfNeeded = true
        closePanel.backgroundColor = .clear
        closePanel.isOpaque = false
        closePanel.hidesOnDeactivate = false
        closePanel.collectionBehavior = collectionBehavior
        closeButton.isBordered = false
        closeButton.title = ""
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .bold))
        closeButton.imagePosition = .imageOnly
        closeButton.contentTintColor = .white
        closeButton.wantsLayer = true
        closeButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.82).cgColor
        closeButton.layer?.cornerRadius = 14
        closeButton.layer?.borderWidth = 1
        closeButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
        closeButton.toolTip = "Clear recording area and switch to Full Screen"
        closeButton.setAccessibilityLabel("Clear recording area")
        closeButton.target = self
        closeButton.action = #selector(dismissArea)
        closePanel.contentView = closeButton
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(at frame: NSRect) {
        setFrame(frame, display: true)
        orderFrontRegardless()
        updateCloseButton()
    }

    override func orderOut(_ sender: Any?) {
        closePanel.orderOut(sender)
        super.orderOut(sender)
    }

    func setRecording(_ on: Bool) {
        view.recording = on
        closeButton.isEnabled = !on
        updateCloseButton()
    }

    static func closeFrame(for area: NSRect, visibleFrame: NSRect) -> NSRect {
        // Keep the full hit target reachable even for a 16-point selection at a display edge.
        let x = min(max(area.maxX - 32, visibleFrame.minX), visibleFrame.maxX - 28)
        let y = min(max(area.maxY - 32, visibleFrame.minY), visibleFrame.maxY - 28)
        return NSRect(x: x, y: y, width: 28, height: 28)
    }

    private func updateCloseButton() {
        guard isVisible, !view.recording, let screen else {
            closePanel.orderOut(nil)
            return
        }
        closePanel.collectionBehavior = collectionBehavior
        closePanel.setFrame(Self.closeFrame(for: frame, visibleFrame: screen.visibleFrame), display: true)
        closePanel.orderFrontRegardless()
    }

    @objc private func dismissArea() {
        guard !view.recording else { return }
        onDismiss()
    }
}
