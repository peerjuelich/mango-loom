import AppKit
import AVFoundation
import QuartzCore

extension NSWindow.CollectionBehavior {
    // A regular Dock app needs to opt into other applications' full-screen Spaces.
    static let recordingOverlay: Self = [.canJoinAllApplications, .canJoinAllSpaces,
                                          .fullScreenAuxiliary, .stationary]
}

/// The view that hosts the camera preview layer, masked to a circle or a
/// rounded rectangle with a soft ring. Click to reveal the control panel;
/// drag to move the bubble.
final class BubbleContentView: NSView {
    private let preview: AVCaptureVideoPreviewLayer
    private let ring = CALayer()
    private let backdrop = CALayer()        // dark fill so the bubble is never transparent
    private let placeholderIcon = CALayer() // shown when no camera is connected
    private let placeholderText = CATextLayer()
    private var recording = false
    private var stalled = false
    var cornerRadius: CGFloat = 90 { didSet { needsLayout = true } }
    var onClick: (() -> Void)?
    var onMove: (() -> Void)?

    private var dragOriginMouse: NSPoint?
    private var dragOriginWindow: NSPoint?
    private var didDrag = false

    init(previewLayer: AVCaptureVideoPreviewLayer) {
        self.preview = previewLayer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true

        backdrop.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1).cgColor
        layer?.addSublayer(backdrop)

        placeholderIcon.contents = Self.symbolImage("video.slash.fill", size: 46)
        placeholderIcon.contentsGravity = .resizeAspect
        layer?.addSublayer(placeholderIcon)

        placeholderText.string = "No camera"
        placeholderText.alignmentMode = .center
        placeholderText.fontSize = 13
        placeholderText.foregroundColor = NSColor(calibratedWhite: 0.75, alpha: 1).cgColor
        placeholderText.contentsScale = 2
        layer?.addSublayer(placeholderText)

        preview.masksToBounds = true
        layer?.addSublayer(preview)

        ring.borderColor = NSColor.white.withAlphaComponent(0.92).cgColor
        ring.borderWidth = 3
        layer?.addSublayer(ring)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setRecording(_ on: Bool) { recording = on; stalled = false; updateRing() }
    func setStalled(_ on: Bool) { stalled = on; updateRing() }

    private func updateRing() {
        let color: NSColor = stalled ? .systemOrange
            : (recording ? .systemRed : NSColor.white.withAlphaComponent(0.92))
        ring.borderColor = color.cgColor
        ring.borderWidth = (recording || stalled) ? 4 : 3
    }

    /// Hide the placeholder (and let the live video show) when a camera is active.
    func setCameraActive(_ active: Bool) {
        placeholderIcon.isHidden = active
        placeholderText.isHidden = active
        preview.isHidden = !active
    }

    private static func symbolImage(_ name: String, size: CGFloat,
                                    color: NSColor = NSColor(calibratedWhite: 0.78, alpha: 1)) -> CGImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        return image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = cornerRadius
        backdrop.frame = bounds
        backdrop.cornerRadius = cornerRadius
        preview.frame = bounds
        preview.cornerRadius = cornerRadius
        ring.frame = bounds
        ring.cornerRadius = cornerRadius
        let iconSide: CGFloat = min(bounds.width, bounds.height) * 0.32
        placeholderIcon.frame = CGRect(x: bounds.midX - iconSide / 2,
                                       y: bounds.midY - iconSide / 2 + 10,
                                       width: iconSide, height: iconSide)
        placeholderText.frame = CGRect(x: 0, y: bounds.midY - iconSide / 2 - 12,
                                       width: bounds.width, height: 16)
        CATransaction.commit()
    }

    // MARK: Click vs. drag (manual, so a tap reliably reveals the panel)

    // Receive clicks even when Mango Loom isn't the active app (e.g. over another
    // app's full-screen window while recording).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        didDrag = false
        dragOriginMouse = NSEvent.mouseLocation
        dragOriginWindow = window?.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragOriginMouse, let dragOriginWindow, let window else { return }
        let now = NSEvent.mouseLocation
        let dx = now.x - dragOriginMouse.x
        let dy = now.y - dragOriginMouse.y
        if abs(dx) > 3 || abs(dy) > 3 { didDrag = true }
        window.setFrameOrigin(NSPoint(x: dragOriginWindow.x + dx, y: dragOriginWindow.y + dy))
        onMove?()
    }

    override func mouseUp(with event: NSEvent) {
        if !didDrag { onClick?() }
    }
}

/// Borderless, always-on-top, draggable + clickable panel containing the camera
/// preview. The standard recorder composites the camera separately so Space
/// transitions cannot remove the face from the saved recording.
final class CameraBubbleWindow: NSPanel {
    private let bubbleView: BubbleContentView

    var onClick: (() -> Void)? {
        get { bubbleView.onClick }
        set { bubbleView.onClick = newValue }
    }
    var onMove: (() -> Void)? {
        get { bubbleView.onMove }
        set { bubbleView.onMove = newValue }
    }

    init(previewLayer: AVCaptureVideoPreviewLayer) {
        bubbleView = BubbleContentView(previewLayer: previewLayer)
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 190, height: 190),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        // Above other apps' full-screen windows so it's visible AND draggable there.
        level = .screenSaver
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isMovableByWindowBackground = false   // we handle dragging ourselves
        hidesOnDeactivate = false
        collectionBehavior = .recordingOverlay
        contentView = bubbleView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setRecording(_ on: Bool) { bubbleView.setRecording(on) }
    func setStalled(_ on: Bool) { bubbleView.setStalled(on) }
    func setCameraActive(_ on: Bool) { bubbleView.setCameraActive(on) }

    /// Resize + reshape the bubble and snap it into the chosen screen corner.
    /// `on` picks WHICH display — must be the display being recorded, or the
    /// bubble won't be in the capture (e.g. area recording on a second monitor).
    func apply(size: BubbleSize, shape: BubbleShape, corner: BubbleCorner, on target: NSScreen? = nil) {
        let d = size.diameter
        let radius: CGFloat = shape == .circle ? d / 2 : 26
        bubbleView.cornerRadius = radius

        guard let screen = target ?? NSScreen.main else {
            setContentSize(NSSize(width: d, height: d))
            return
        }
        let visible = screen.visibleFrame
        let pad: CGFloat = 28
        let x: CGFloat
        let y: CGFloat
        switch corner {
        case .bottomLeft:  x = visible.minX + pad;     y = visible.minY + pad
        case .bottomRight: x = visible.maxX - d - pad; y = visible.minY + pad
        case .topLeft:     x = visible.minX + pad;     y = visible.maxY - d - pad
        case .topRight:    x = visible.maxX - d - pad; y = visible.maxY - d - pad
        }
        setFrame(NSRect(x: x, y: y, width: d, height: d), display: true)
        bubbleView.onMove?()
    }

    /// Resize + reshape in place, keeping the current center — used for size/shape
    /// changes mid-session so the bubble never jumps back to a corner.
    func resize(size: BubbleSize, shape: BubbleShape) {
        let d = size.diameter
        bubbleView.cornerRadius = shape == .circle ? d / 2 : 26
        let center = NSPoint(x: frame.midX, y: frame.midY)
        setFrame(NSRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d), display: true)
        bubbleView.onMove?()
    }
}
