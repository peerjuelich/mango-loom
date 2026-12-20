import AppKit

/// Scrolling script reader for Presenter mode. It sits near the top of the screen
/// (eye-line to the lens) and auto-scrolls the script at an adjustable speed. It is
/// one of Mango Loom's own windows, so the ScreenCaptureKit filter excludes it —
/// you read it while recording, but it never appears in the video.
final class TeleprompterView: NSView {
    private let scroll = NSScrollView()
    private let text = NSTextView()
    private let topFade = CAGradientLayer()
    private let bottomFade = CAGradientLayer()
    private let guideLine = CALayer()

    private var fontSize: CGFloat = 34
    private var mirrored = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.04, alpha: 0.72).cgColor
        layer?.cornerRadius = 18

        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none

        text.wantsLayer = true
        text.isEditable = false
        text.isSelectable = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 44, height: 40)
        text.textColor = .white
        scroll.documentView = text
        addSubview(scroll)

        // reading guide line across the middle
        guideLine.backgroundColor = NSColor(calibratedRed: 1, green: 0.55, blue: 0.18, alpha: 0.55).cgColor
        layer?.addSublayer(guideLine)

        // soft fades top and bottom so lines appear/disappear gently
        for (g, up) in [(topFade, true), (bottomFade, false)] {
            g.colors = [NSColor(calibratedWhite: 0.04, alpha: 0.95).cgColor,
                        NSColor(calibratedWhite: 0.04, alpha: 0).cgColor]
            g.startPoint = CGPoint(x: 0.5, y: up ? 1 : 0)
            g.endPoint = CGPoint(x: 0.5, y: up ? 0 : 1)
            layer?.addSublayer(g)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setScript(_ s: String) {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineSpacing = fontSize * 0.42
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: para,
        ]
        let body = s.trimmingCharacters(in: .whitespacesAndNewlines)
        text.textStorage?.setAttributedString(
            NSAttributedString(string: body.isEmpty ? "Add your script in the Presenter panel…" : body, attributes: attrs))
        layoutDocument()
        scrollToTop()
    }

    func setFontSize(_ pt: CGFloat) {
        guard fontSize != pt else { return }
        let position = progress
        fontSize = pt
        setScript(text.string)
        offset = position * maxOffset
        apply()
    }

    func setMirror(_ on: Bool) {
        mirrored = on
        text.layer?.setAffineTransform(on ? CGAffineTransform(scaleX: -1, y: 1) : .identity)
    }

    /// Give the text a full-width column and size the document to its content, with
    /// enough head/tail padding that the first and last lines can reach the middle.
    private func layoutDocument() {
        let w = max(200, bounds.width)
        text.textContainer?.containerSize = NSSize(width: w, height: .greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.frame = NSRect(x: 0, y: 0, width: w, height: 10)
        text.layoutManager?.ensureLayout(for: text.textContainer!)
        let used = text.layoutManager?.usedRect(for: text.textContainer!).height ?? 0
        let pad = bounds.height * 0.5
        text.minSize = NSSize(width: w, height: used + pad * 2)
        text.frame = NSRect(x: 0, y: 0, width: w, height: used + pad * 2)
        text.textContainerInset = NSSize(width: 44, height: pad)
    }

    // MARK: scrolling

    private var maxOffset: CGFloat {
        max(0, (text.frame.height) - scroll.contentView.bounds.height)
    }
    var progress: CGFloat {
        maxOffset > 0 ? offset / maxOffset : 1
    }
    private var offset: CGFloat = 0

    func scrollToTop() { offset = 0; apply() }

    /// Advance the script; returns false once it has reached the end.
    @discardableResult
    func step(_ dy: CGFloat) -> Bool {
        guard maxOffset > 0 else { return false }
        offset = max(0, min(maxOffset, offset + dy))
        apply()
        return offset < maxOffset
    }

    private func apply() {
        // flipped document: larger y = further down
        offset = min(maxOffset, offset)
        let flipped = text.isFlipped
        let y = flipped ? offset : (maxOffset - offset)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scroll.frame = bounds
        let fadeH = bounds.height * 0.28
        topFade.frame = CGRect(x: 0, y: bounds.height - fadeH, width: bounds.width, height: fadeH)
        bottomFade.frame = CGRect(x: 0, y: 0, width: bounds.width, height: fadeH)
        guideLine.frame = CGRect(x: 22, y: bounds.midY - 1, width: bounds.width - 44, height: 2)
        CATransaction.commit()
        layoutDocument()
        apply()
    }
}

final class TeleprompterWindow: NSPanel {
    private let view = TeleprompterView(frame: .zero)
    private var timer: Timer?
    private var speed: CGFloat = 1.0        // multiplier
    private let basePointsPerTick: CGFloat = 1.1   // at 60 fps ≈ 66 pt/s

    /// Fired when the script scrolls off the end.
    var onFinished: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        // Above the full-screen camera so it stays readable in "face" mode.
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

    var isRunning: Bool { timer != nil }

    func setScript(_ s: String) { view.setScript(s) }
    func setFontSize(_ pt: CGFloat) { view.setFontSize(pt) }
    func setSpeed(_ mult: Double) { speed = max(0.1, CGFloat(mult)) }
    func setMirror(_ on: Bool) { view.setMirror(on) }
    func restart() { view.scrollToTop() }

    func play() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if !self.view.step(self.basePointsPerTick * self.speed) {
                self.pause()
                self.onFinished?()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func pause() {
        timer?.invalidate()
        timer = nil
    }

    /// Place a reading band across the top third of the given screen.
    func place(on screen: NSScreen?) {
        guard let vf = (screen ?? NSScreen.main)?.frame else { return }
        let w = min(1100, vf.width - 160)
        let h = vf.height * 0.34
        let x = vf.midX - w / 2
        let y = vf.maxY - h - 70
        setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
    }
}
