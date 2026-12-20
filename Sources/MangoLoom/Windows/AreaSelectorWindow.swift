import AppKit

/// Full-screen dimmed overlay. The user drags a rectangle; on mouse-up the
/// selection (in screen-local, bottom-left points) is handed back. Esc cancels.
final class AreaSelectorView: NSView {
    var onFinish: ((NSRect?) -> Void)?
    private var anchor: NSPoint?
    private var selection: NSRect = .zero

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) {
        anchor = convert(event.locationInWindow, from: nil)
        selection = .zero
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        let p = convert(event.locationInWindow, from: nil)
        selection = NSRect(x: min(anchor.x, p.x),
                           y: min(anchor.y, p.y),
                           width: abs(p.x - anchor.x),
                           height: abs(p.y - anchor.y)).intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let valid = selection.width >= 16 && selection.height >= 16
        onFinish?(valid ? selection : nil)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onFinish?(nil) }   // Esc
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.38).setFill()
        bounds.fill()

        guard selection.width > 0, selection.height > 0 else {
            drawHint()
            return
        }
        // Punch a clear hole so the user sees exactly what will be captured.
        NSGraphicsContext.current?.cgContext.clear(selection)

        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(rect: selection.insetBy(dx: -1, dy: -1))
        border.lineWidth = 2
        border.stroke()

        let dims = "\(Int(selection.width)) × \(Int(selection.height))"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let size = dims.size(withAttributes: attrs)
        let pad: CGFloat = 6
        let bg = NSRect(x: selection.midX - size.width / 2 - pad,
                        y: selection.maxY + 8,
                        width: size.width + pad * 2,
                        height: size.height + pad)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: bg, xRadius: 5, yRadius: 5).fill()
        dims.draw(at: NSPoint(x: bg.minX + pad, y: bg.minY + pad / 2), withAttributes: attrs)
    }

    private func drawHint() {
        let hint = "Drag to select an area  ·  Esc to cancel"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.9)
        ]
        let size = hint.size(withAttributes: attrs)
        hint.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY),
                  withAttributes: attrs)
    }
}

final class AreaSelectorWindow: NSPanel {
    init(screen: NSScreen, onFinish: @escaping (NSRect?) -> Void) {
        super.init(contentRect: screen.frame,
                   styleMask: [.borderless],
                   backing: .buffered,
                   defer: false)
        level = .screenSaver
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let view = AreaSelectorView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.onFinish = onFinish
        contentView = view
        setFrame(screen.frame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
