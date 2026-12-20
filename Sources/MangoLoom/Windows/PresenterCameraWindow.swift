import AppKit
import AVFoundation
import QuartzCore

/// Full-screen camera view for Presenter mode — the camera fills the whole screen
/// like a FaceTime self-view. It carries its own preview layer bound to the shared
/// capture session (so it can run alongside the corner bubble's layer), and it is
/// re-admitted into the ScreenCaptureKit filter exactly like the bubble: when it's
/// on screen the recording shows the face; when hidden, the recording shows the
/// desktop. That show/hide is the "me ↔ my screen" switch.
final class PresenterCameraView: NSView {
    private let preview: AVCaptureVideoPreviewLayer
    private let backdrop = CALayer()
    private let placeholder = CATextLayer()
    private var mirrored = true

    init(session: AVCaptureSession) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true

        backdrop.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(backdrop)

        placeholder.string = "Camera off"
        placeholder.alignmentMode = .center
        placeholder.fontSize = 26
        placeholder.foregroundColor = NSColor(calibratedWhite: 0.7, alpha: 1).cgColor
        placeholder.contentsScale = 2
        layer?.addSublayer(placeholder)

        preview.videoGravity = .resizeAspectFill
        preview.masksToBounds = true
        layer?.addSublayer(preview)
        applyMirror()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setMirror(_ on: Bool) { mirrored = on; applyMirror() }

    private func applyMirror() {
        guard let connection = preview.connection else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        if connection.isVideoMirroringSupported { connection.isVideoMirrored = mirrored }
    }

    func setCameraActive(_ active: Bool) {
        preview.isHidden = !active
        placeholder.isHidden = active
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop.frame = bounds
        preview.frame = bounds
        placeholder.frame = CGRect(x: 0, y: bounds.midY - 18, width: bounds.width, height: 36)
        CATransaction.commit()
    }
}

/// Borderless full-screen panel that hosts the presenter camera view. Non-activating
/// so it never steals focus; sits above regular windows but below the teleprompter
/// and the presenter controls so those stay readable/clickable over the face.
final class PresenterCameraWindow: NSPanel {
    private let view: PresenterCameraView

    init(session: AVCaptureSession) {
        view = PresenterCameraView(session: session)
        super.init(contentRect: NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .screenSaver
        backgroundColor = .black
        isOpaque = true
        hasShadow = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setMirror(_ on: Bool) { view.setMirror(on) }
    func setCameraActive(_ on: Bool) { view.setCameraActive(on) }

    /// Cover the given screen (defaults to the main display).
    func cover(_ screen: NSScreen? = nil) {
        let f = (screen ?? NSScreen.main)?.frame ?? frame
        setFrame(f, display: true)
    }
}
