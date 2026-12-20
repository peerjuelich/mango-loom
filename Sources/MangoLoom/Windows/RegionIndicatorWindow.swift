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
        if badge.minY > inset.minY {
            stroke.setFill()
            NSBezierPath(roundedRect: badge, xRadius: 4, yRadius: 4).fill()
            label.draw(at: NSPoint(x: badge.minX + pad, y: badge.minY + pad), withAttributes: attrs)
        }
    }
}

/// Transparent, click-through, always-on-top overlay that outlines the selected
/// recording area. Belongs to our app, so ScreenCaptureKit excludes it from the
/// recording — visible to the user only.
final class RegionIndicatorWindow: NSPanel {
    private let view = RegionIndicatorView()

    init() {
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
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(at frame: NSRect) {
        setFrame(frame, display: true)
        orderFrontRegardless()
    }

    func setRecording(_ on: Bool) { view.recording = on }
}
