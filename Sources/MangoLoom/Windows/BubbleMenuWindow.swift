import AppKit

/// One entry in the bubble's options menu.
struct BubbleMenuItem {
    var title: String
    var checked = false
    var children: [BubbleMenuItem]? = nil
    var action: (() -> Void)? = nil
    var isSeparator = false
    static var separator: BubbleMenuItem { BubbleMenuItem(title: "", isSeparator: true) }
}

/// We can't use NSMenu for the bubble: the bubble panel sits at `.screenSaver`
/// level so it stays visible over other apps' full-screen spaces — but an NSMenu
/// pops up *below* that level (so it opens behind the bubble on the desktop) and
/// doesn't render at all over a full-screen space. So we draw the menu ourselves
/// in a panel at the same high level, joining all spaces, with drill-down submenus.
private final class BubbleMenuContentView: NSView {
    private var stack: [[BubbleMenuItem]] = []
    private var hover = -1
    var onPick: (() -> Void)?

    private let rowH: CGFloat = 30, sepH: CGFloat = 11, colW: CGFloat = 256, pad: CGFloat = 7

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    func set(_ items: [BubbleMenuItem]) { stack = [items]; rebuild() }

    private var current: [BubbleMenuItem] { stack.last ?? [] }
    private var showsBack: Bool { stack.count > 1 }

    var fittingHeight: CGFloat {
        var h = pad * 2
        if showsBack { h += rowH }
        for it in current { h += it.isSeparator ? sepH : rowH }
        return h
    }
    var fittingWidth: CGFloat { colW }

    private func rebuild() {
        hover = -1
        setFrameSize(NSSize(width: colW, height: fittingHeight))
        window?.setContentSize(NSSize(width: colW, height: fittingHeight))
        for a in trackingAreas { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
        needsDisplay = true
    }

    private struct VRow { let rect: NSRect; let item: BubbleMenuItem?; let back: Bool }
    private func rows() -> [VRow] {
        var out: [VRow] = []; var y = pad
        if showsBack { out.append(VRow(rect: NSRect(x: 0, y: y, width: colW, height: rowH), item: nil, back: true)); y += rowH }
        for it in current {
            let h = it.isSeparator ? sepH : rowH
            out.append(VRow(rect: NSRect(x: 0, y: y, width: colW, height: h), item: it, back: false)); y += h
        }
        return out
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.14, alpha: 0.98).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).fill()
        NSColor.white.withAlphaComponent(0.08).setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12).stroke()

        for (i, r) in rows().enumerated() {
            if let it = r.item, it.isSeparator {
                NSColor.white.withAlphaComponent(0.12).setFill()
                NSRect(x: 12, y: r.rect.midY, width: colW - 24, height: 1).fill()
                continue
            }
            let hot = (i == hover)
            if hot {
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: r.rect.insetBy(dx: 5, dy: 1), xRadius: 7, yRadius: 7).fill()
            }
            let fg: NSColor = hot ? .white : NSColor(calibratedWhite: 0.93, alpha: 1)
            let title = r.back ? "‹  Back" : (r.item?.title ?? "")
            if r.item?.checked == true { drawText("✓", x: 13, row: r.rect, color: fg, weight: .bold) }
            drawText(title, x: 34, row: r.rect, color: fg)
            if r.item?.children != nil { drawText("›", x: colW - 22, row: r.rect, color: fg, weight: .bold) }
        }
    }

    private func drawText(_ s: String, x: CGFloat, row: NSRect, color: NSColor, weight: NSFont.Weight = .regular) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: weight), .foregroundColor: color]
        let h = NSString(string: s).size(withAttributes: attrs).height
        NSString(string: s).draw(at: NSPoint(x: x, y: row.midY - h / 2), withAttributes: attrs)
    }

    override func mouseMoved(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let idx = rows().firstIndex { $0.rect.contains(p) && !($0.item?.isSeparator ?? false) } ?? -1
        if idx != hover { hover = idx; needsDisplay = true }
    }
    override func mouseExited(with e: NSEvent) { if hover != -1 { hover = -1; needsDisplay = true } }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        guard let r = rows().first(where: { $0.rect.contains(p) }) else { return }
        if r.back { if stack.count > 1 { stack.removeLast(); rebuild() }; return }
        guard let it = r.item, !it.isSeparator else { return }
        if let children = it.children { Log.write("MENU open submenu: \(it.title)"); stack.append(children); rebuild(); return }
        Log.write("MENU pick: \(it.title)")
        it.action?()
        onPick?()
    }
}

private final class MenuCatcherView: NSView {
    var onClick: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

final class BubbleMenuWindow: NSPanel {
    private let content = BubbleMenuContentView()
    private var catcher: NSPanel?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 256, height: 120),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = content
        content.onPick = { [weak self] in self?.dismiss() }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Show the menu near a screen point (bottom-left origin), opening upward and
    /// clamped fully on screen. A full-screen catcher behind it dismisses on an
    /// outside click.
    func show(_ items: [BubbleMenuItem], at point: NSPoint) {
        dismiss()   // re-opening must never leak the previous click-catcher panel
        content.set(items)
        let size = NSSize(width: content.fittingWidth, height: content.fittingHeight)
        setContentSize(size)
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        var x = point.x - 34
        var y = point.y - 6                 // panel origin at bottom → menu opens upward
        if let vf = screen?.frame {
            x = min(max(vf.minX + 6, x), vf.maxX - size.width - 6)
            y = min(max(vf.minY + 6, y), vf.maxY - size.height - 6)
        }
        setFrameOrigin(NSPoint(x: x, y: y))

        let cat = NSPanel(contentRect: unionScreens(),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        cat.isFloatingPanel = true
        cat.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        cat.backgroundColor = .clear
        cat.isOpaque = false
        cat.hasShadow = false
        cat.hidesOnDeactivate = false
        cat.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let cv = MenuCatcherView(); cv.onClick = { [weak self] in self?.dismiss() }
        cat.contentView = cv
        cat.orderFrontRegardless()
        catcher = cat
        orderFrontRegardless()
    }

    func dismiss() {
        catcher?.orderOut(nil); catcher = nil
        orderOut(nil)
    }

    private func unionScreens() -> NSRect {
        NSScreen.screens.reduce(NSRect.zero) { $0.union($1.frame) }
    }
}
