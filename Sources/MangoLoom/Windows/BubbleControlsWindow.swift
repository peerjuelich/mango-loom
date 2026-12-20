import AppKit

/// The control pill that rides on the camera bubble (menu / record / pause /
/// retake / stop), drawn in its own window so it stays out of the recording.
/// Its window sits ONE LEVEL ABOVE the bubble so re-fronting the bubble can
/// never bury it — that z-order race is exactly what made the controls
/// "disappear" as soon as a recording started.
final class BubbleControlsView: NSView {
    enum Kind { case menu, start, primary, retake, stop }

    var onMenu: (() -> Void)?      // open the camera options menu
    var onStart: (() -> Void)?     // begin recording (idle)
    var onPrimary: (() -> Void)?   // pause (recording) / continue (paused)
    var onRetake: (() -> Void)?    // re-record the last clip (needs confirm tap)
    var onStop: (() -> Void)?      // finish & save
    var phase: RecordingPhase = .idle { didSet { disarmRetake(); invalidateIntrinsicContentSize(); needsDisplay = true } }
    var editable = false { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }

    private let buttonSize: CGFloat = 34
    private let spacing: CGFloat = 10
    private let pad: CGFloat = 8

    // Retake is destructive (drops the last clip), so it takes TWO taps:
    // first arms it (turns orange), second within 2.5 s executes.
    private var retakeArmed = false
    private var retakeDisarmTimer: Timer?

    /// Retake only makes sense once at least one clip is finished (paused).
    private var kinds: [Kind] {
        switch phase {
        case .idle:      return [.menu, .start]
        case .recording: return editable ? [.menu, .stop] : [.menu, .primary, .stop]
        case .paused:    return [.menu, .primary, .retake, .stop]
        }
    }

    var pillSize: NSSize {
        let n = CGFloat(max(kinds.count, 1))
        return NSSize(width: pad * 2 + buttonSize * n + spacing * (n - 1),
                      height: pad * 2 + buttonSize)
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    private func rect(at index: Int) -> NSRect {
        NSRect(x: pad + CGFloat(index) * (buttonSize + spacing),
               y: pad, width: buttonSize, height: buttonSize)
    }

    private func look(for kind: Kind) -> (symbol: String, tint: NSColor, fill: NSColor) {
        let plain = NSColor.white.withAlphaComponent(0.14)
        switch kind {
        case .menu:    return ("ellipsis", .white, plain)
        case .start:   return ("record.circle.fill", .white, NSColor.systemRed.withAlphaComponent(0.85))
        case .primary: return (phase == .recording ? "pause.fill" : "play.fill", .white, plain)
        case .retake:  return (retakeArmed ? "checkmark" : "arrow.counterclockwise",
                               .white, retakeArmed ? NSColor.systemOrange.withAlphaComponent(0.9) : plain)
        case .stop:    return ("stop.fill", .white, NSColor.systemRed.withAlphaComponent(0.85))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.62).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()

        for (i, kind) in kinds.enumerated() {
            let l = look(for: kind)
            l.fill.setFill()
            NSBezierPath(ovalIn: rect(at: i)).fill()
            if let img = Self.symbol(l.symbol, size: 14, color: l.tint) {
                let s: CGFloat = 15, r = rect(at: i)
                img.draw(in: NSRect(x: r.midX - s / 2, y: r.midY - s / 2, width: s, height: s))
            }
        }
    }

    private func disarmRetake() {
        retakeDisarmTimer?.invalidate(); retakeDisarmTimer = nil
        if retakeArmed { retakeArmed = false; needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        // Strict hit zones (tiny 2px grace, NO overlap between neighbors): a
        // borderline tap between Retake and Stop must never fire the wrong one.
        for (i, kind) in kinds.enumerated() where rect(at: i).insetBy(dx: -2, dy: -2).contains(p) {
            switch kind {
            case .menu:
                Log.write("PILL press: menu")
                disarmRetake(); onMenu?()
            case .start:
                Log.write("PILL press: start")
                disarmRetake(); onStart?()
            case .primary:
                Log.write("PILL press: \(phase == .recording ? "pause" : "continue")")
                disarmRetake(); onPrimary?()
            case .retake:
                if retakeArmed {
                    Log.write("PILL press: retake CONFIRMED — dropping last clip")
                    disarmRetake(); onRetake?()
                } else {
                    Log.write("PILL press: retake (armed, tap again to confirm)")
                    retakeArmed = true; needsDisplay = true
                    retakeDisarmTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
                        Task { @MainActor in self?.disarmRetake() }
                    }
                }
            case .stop:
                Log.write("PILL press: STOP (finish & save)")
                disarmRetake(); onStop?()
            }
            return
        }
        Log.write("PILL press: missed all buttons")
    }

    static func symbol(_ name: String, size: CGFloat, color: NSColor) -> NSImage? {
        var cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .bold)
        cfg = cfg.applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
    }
}

final class BubbleControlsWindow: NSPanel {
    private let view = BubbleControlsView()

    init(onMenu: @escaping () -> Void, onStart: @escaping () -> Void, onPrimary: @escaping () -> Void,
         onRetake: @escaping () -> Void, onStop: @escaping () -> Void) {
        view.onMenu = onMenu
        view.onStart = onStart
        view.onPrimary = onPrimary
        view.onRetake = onRetake
        view.onStop = onStop
        super.init(contentRect: NSRect(origin: .zero, size: view.pillSize),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        // ONE ABOVE the bubble (.screenSaver): re-fronting the bubble on every
        // phase change used to bury the pill behind the camera circle — the
        // "controls vanish once recording starts" bug. A dedicated higher level
        // makes that ordering race impossible.
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    var pillSize: NSSize { view.pillSize }
    func setPhase(_ phase: RecordingPhase) {
        view.phase = phase
        setContentSize(view.pillSize)   // button count changes with phase
    }
    func setEditable(_ on: Bool) {
        view.editable = on
        setContentSize(view.pillSize)
    }
}
