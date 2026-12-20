import AppKit

/// Floating control bar shown during a Presenter recording. It sits above the
/// full-screen camera and (being one of the app's own windows) never appears in
/// the recording. Buttons: teleprompter play/pause, restart, me↔screen, stop.
final class PresenterControlsView: NSView {
    enum Kind { case play, restart, swap, stop }

    var onPlay: (() -> Void)?
    var onRestart: (() -> Void)?
    var onSwap: (() -> Void)?
    var onStop: (() -> Void)?

    var running = false { didSet { needsDisplay = true } }
    var showingScreen = false { didSet { needsDisplay = true } }

    private let kinds: [Kind] = [.play, .restart, .swap, .stop]
    private let buttonSize: CGFloat = 34
    private let spacing: CGFloat = 10
    private let pad: CGFloat = 9

    var pillSize: NSSize {
        let n = CGFloat(kinds.count)
        return NSSize(width: pad * 2 + buttonSize * n + spacing * (n - 1), height: pad * 2 + buttonSize)
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    private func rect(at i: Int) -> NSRect {
        NSRect(x: pad + CGFloat(i) * (buttonSize + spacing), y: pad, width: buttonSize, height: buttonSize)
    }

    private func symbolAndTint(_ k: Kind) -> (String, NSColor) {
        switch k {
        case .play:    return (running ? "pause.fill" : "play.fill", .white)
        case .restart: return ("arrow.counterclockwise", .white)
        case .swap:    return (showingScreen ? "person.crop.square" : "rectangle.on.rectangle", NSColor.systemOrange)
        case .stop:    return ("stop.fill", NSColor.systemRed)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.66).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        for (i, k) in kinds.enumerated() {
            let (sym, tint) = symbolAndTint(k)
            NSColor.white.withAlphaComponent(0.14).setFill()
            NSBezierPath(ovalIn: rect(at: i)).fill()
            if let img = Self.symbol(sym, size: 15, color: tint) {
                let s: CGFloat = 16, r = rect(at: i)
                img.draw(in: NSRect(x: r.midX - s / 2, y: r.midY - s / 2, width: s, height: s))
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        for (i, k) in kinds.enumerated() where rect(at: i).insetBy(dx: -spacing / 2, dy: -4).contains(p) {
            switch k {
            case .play:    onPlay?()
            case .restart: onRestart?()
            case .swap:    onSwap?()
            case .stop:    onStop?()
            }
            return
        }
    }

    static func symbol(_ name: String, size: CGFloat, color: NSColor) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }
}

final class PresenterControlsWindow: NSPanel {
    private let view = PresenterControlsView()

    init(onPlay: @escaping () -> Void, onRestart: @escaping () -> Void,
         onSwap: @escaping () -> Void, onStop: @escaping () -> Void) {
        view.onPlay = onPlay; view.onRestart = onRestart; view.onSwap = onSwap; view.onStop = onStop
        super.init(contentRect: NSRect(origin: .zero, size: view.pillSize),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = view
        setContentSize(view.pillSize)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setRunning(_ on: Bool) { view.running = on }
    func setShowingScreen(_ on: Bool) { view.showingScreen = on }

    /// Sit centered near the bottom of the given screen.
    func place(on screen: NSScreen?) {
        guard let vf = (screen ?? NSScreen.main)?.visibleFrame else { return }
        let s = view.pillSize
        setFrame(NSRect(x: vf.midX - s.width / 2, y: vf.minY + 26, width: s.width, height: s.height), display: true)
    }
}
