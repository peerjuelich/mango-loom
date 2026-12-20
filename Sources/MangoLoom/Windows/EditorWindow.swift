import AppKit
import AVFoundation

/// Screen video with a circular camera overlay whose position/size is driven by
/// keyframes. Scrub the timeline to a time and drag the circle → a keyframe is
/// created/updated at that time. Between keyframes the circle interpolates.
final class EditorPreviewView: NSView {
    private let screenPlayer: AVPlayer
    private let cameraPlayer: AVPlayer
    private let screenLayer = AVPlayerLayer()
    private let cameraContainer = CALayer()
    private let cameraLayer = AVPlayerLayer()
    private var screenSize = CGSize(width: 16, height: 9)
    private var dragging = false
    private var timeObserver: Any?

    var keyframes: [Keyframe]
    private(set) var currentTime: Double = 0
    var duration: Double = 0

    var onKeyframesChanged: (([Keyframe]) -> Void)?
    var onTimeChanged: ((Double) -> Void)?

    init(screenURL: URL, cameraURL: URL, keyframes: [Keyframe]) {
        self.keyframes = keyframes.isEmpty ? [Keyframe(t: 0, layout: .defaultBottomRight)] : keyframes.sorted { $0.t < $1.t }
        screenPlayer = AVPlayer(url: screenURL)
        cameraPlayer = AVPlayer(url: cameraURL)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        screenLayer.player = screenPlayer
        screenLayer.videoGravity = .resizeAspect
        layer?.addSublayer(screenLayer)

        cameraLayer.player = cameraPlayer
        cameraLayer.videoGravity = .resizeAspectFill
        cameraContainer.masksToBounds = true
        cameraContainer.borderColor = NSColor.white.withAlphaComponent(0.9).cgColor
        cameraContainer.borderWidth = 2
        cameraContainer.addSublayer(cameraLayer)
        layer?.addSublayer(cameraContainer)

        for p in [screenPlayer, cameraPlayer] {
            p.actionAtItemEnd = .pause
        }
        timeObserver = screenPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            guard let self, self.screenPlayer.rate > 0 else { return }
            self.currentTime = t.seconds
            self.needsLayout = true
            self.onTimeChanged?(self.currentTime)
        }

        Task { @MainActor in
            if let vt = try? await AVURLAsset(url: screenURL).loadTracks(withMediaType: .video).first {
                if let sz = try? await vt.load(.naturalSize) { self.screenSize = sz }
            }
            let d = (try? await AVURLAsset(url: screenURL).load(.duration))?.seconds ?? 0
            self.duration = d
            self.needsLayout = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var isPlaying: Bool { screenPlayer.rate > 0 }

    func play() { screenPlayer.play(); cameraPlayer.play() }
    func pause() { screenPlayer.pause(); cameraPlayer.pause() }

    func seek(to t: Double) {
        currentTime = max(0, min(t, duration > 0 ? duration : t))
        let cm = CMTime(seconds: currentTime, preferredTimescale: 600)
        screenPlayer.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        cameraPlayer.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        needsLayout = true
    }

    private var currentLayout: BubbleLayout { BubbleTrack.layout(at: currentTime, keyframes: keyframes) }

    private var contentRect: CGRect {
        let b = bounds
        guard screenSize.width > 0, screenSize.height > 0, b.width > 0, b.height > 0 else { return b }
        let s = min(b.width / screenSize.width, b.height / screenSize.height)
        let w = screenSize.width * s, h = screenSize.height * s
        return CGRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h)
    }

    override func layout() {
        super.layout()
        let l = currentLayout
        CATransaction.begin(); CATransaction.setDisableActions(true)
        screenLayer.frame = bounds
        let cr = contentRect
        let d = l.diameter * cr.width
        let cx = cr.minX + l.centerX * cr.width
        let cy = cr.minY + (1 - l.centerY) * cr.height
        cameraContainer.frame = CGRect(x: cx - d / 2, y: cy - d / 2, width: d, height: d)
        cameraContainer.cornerRadius = d * min(0.5, max(0, l.cornerRatio))
        cameraLayer.frame = cameraContainer.bounds
        cameraLayer.setAffineTransform(l.mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity)
        CATransaction.commit()
    }

    override func resetCursorRects() { addCursorRect(cameraContainer.frame, cursor: .openHand) }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        dragging = cameraContainer.frame.insetBy(dx: -12, dy: -12).contains(p)
    }
    override func mouseDragged(with event: NSEvent) {
        guard dragging else { return }
        let p = convert(event.locationInWindow, from: nil)
        let cr = contentRect
        guard cr.width > 0 else { return }
        var l = currentLayout
        l.centerX = min(1, max(0, (p.x - cr.minX) / cr.width))
        l.centerY = min(1, max(0, 1 - (p.y - cr.minY) / cr.height))
        upsert(l)
    }
    override func mouseUp(with event: NSEvent) { dragging = false }

    /// Insert or replace the keyframe at the current time.
    private func upsert(_ layout: BubbleLayout) {
        if let i = keyframes.firstIndex(where: { abs($0.t - currentTime) < 0.12 }) {
            keyframes[i].layout = layout
        } else {
            keyframes.append(Keyframe(t: currentTime, layout: layout))
            keyframes.sort { $0.t < $1.t }
        }
        onKeyframesChanged?(keyframes)
        needsLayout = true
    }

    func addKeyframe() { upsert(currentLayout) }
    func deleteNearestKeyframe() {
        guard keyframes.count > 1 else { return }
        if let i = keyframes.enumerated().min(by: { abs($0.element.t - currentTime) < abs($1.element.t - currentTime) })?.offset {
            keyframes.remove(at: i)
            onKeyframesChanged?(keyframes)
            needsLayout = true
        }
    }
    func setDiameter(_ d: CGFloat) { var l = currentLayout; l.diameter = d; upsert(l) }
    func setShape(circle: Bool)   { var l = currentLayout; l.cornerRatio = circle ? 0.5 : 0.2; upsert(l) }
    func setMirror(_ on: Bool)    { var l = currentLayout; l.mirrored = on; upsert(l) }

    deinit { if let timeObserver { screenPlayer.removeTimeObserver(timeObserver) } }
}

final class EditorWindow: NSWindow {
    private let preview: EditorPreviewView
    private let playhead = NSSlider()
    private let timeLabel = NSTextField(labelWithString: "0:00 / 0:00")
    private let kfLabel = NSTextField(labelWithString: "1 keyframe")
    private let playButton = NSButton(title: "Play", target: nil, action: nil)
    private let exportButton = NSButton(title: "Export", target: nil, action: nil)

    /// (keyframes) — persist project edits.
    var onSave: (([Keyframe]) -> Void)?
    /// (keyframes) — render the final video.
    var onExport: (([Keyframe]) -> Void)?

    init(screenURL: URL, cameraURL: URL, keyframes: [Keyframe]) {
        preview = EditorPreviewView(screenURL: screenURL, cameraURL: cameraURL, keyframes: keyframes)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 940, height: 660),
                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        title = "Edit — scrub & drag the circle to set keyframes"
        isReleasedWhenClosed = false
        collectionBehavior = [.fullScreenAuxiliary]

        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.onKeyframesChanged = { [weak self] kf in self?.refreshLabels(kf) }
        preview.onTimeChanged = { [weak self] t in self?.syncPlayhead(t) }

        playhead.minValue = 0; playhead.maxValue = 1; playhead.doubleValue = 0
        playhead.target = self; playhead.action = #selector(scrub(_:))
        playhead.translatesAutoresizingMaskIntoConstraints = false

        playButton.bezelStyle = .rounded; playButton.target = self; playButton.action = #selector(togglePlay)
        let addKF = NSButton(title: "Add Keyframe", target: self, action: #selector(addKF))
        addKF.bezelStyle = .rounded
        let delKF = NSButton(title: "Delete", target: self, action: #selector(delKF))
        delKF.bezelStyle = .rounded
        let size = NSSlider(value: 0.18, minValue: 0.08, maxValue: 0.45, target: self, action: #selector(sizeChanged(_:)))
        size.widthAnchor.constraint(equalToConstant: 120).isActive = true
        let shape = NSSegmentedControl(labels: ["Circle", "Rounded"], trackingMode: .selectOne, target: self, action: #selector(shapeChanged(_:)))
        shape.selectedSegment = 0
        let mirror = NSButton(checkboxWithTitle: "Mirror", target: self, action: #selector(mirrorChanged(_:)))
        let saveButton = NSButton(title: "Save", target: self, action: #selector(saveTapped)); saveButton.bezelStyle = .rounded
        exportButton.bezelStyle = .rounded; exportButton.target = self; exportButton.action = #selector(exportTapped); exportButton.keyEquivalent = "\r"

        let controls = NSStackView(views: [playButton, addKF, delKF, NSTextField(labelWithString: "Size"), size, shape, mirror, NSView(), saveButton, exportButton])
        controls.spacing = 10
        controls.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        controls.translatesAutoresizingMaskIntoConstraints = false

        let timeRow = NSStackView(views: [timeLabel, playhead, kfLabel])
        timeRow.spacing = 10
        timeRow.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 0, right: 14)
        timeRow.translatesAutoresizingMaskIntoConstraints = false
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        kfLabel.font = .systemFont(ofSize: 11)
        kfLabel.textColor = .secondaryLabelColor

        let container = NSView()
        container.addSubview(preview); container.addSubview(timeRow); container.addSubview(controls)
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: container.topAnchor),
            preview.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: timeRow.topAnchor),
            timeRow.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            timeRow.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            timeRow.bottomAnchor.constraint(equalTo: controls.topAnchor),
            controls.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            controls.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            controls.heightAnchor.constraint(equalToConstant: 46),
        ])
        contentView = container
        center()
        refreshLabels(preview.keyframes)
    }

    private func refreshLabels(_ kf: [Keyframe]) {
        kfLabel.stringValue = "\(kf.count) keyframe\(kf.count == 1 ? "" : "s")"
    }
    private func syncPlayhead(_ t: Double) {
        if preview.duration > 0 { playhead.doubleValue = t / preview.duration }
        timeLabel.stringValue = "\(fmt(t)) / \(fmt(preview.duration))"
    }
    private func fmt(_ s: Double) -> String {
        let i = Int(s); return String(format: "%d:%02d", i / 60, i % 60)
    }

    @objc private func scrub(_ s: NSSlider) {
        preview.pause(); playButton.title = "Play"
        preview.seek(to: s.doubleValue * preview.duration)
        timeLabel.stringValue = "\(fmt(preview.currentTime)) / \(fmt(preview.duration))"
    }
    @objc private func togglePlay() {
        if preview.isPlaying { preview.pause(); playButton.title = "Play" }
        else { preview.play(); playButton.title = "Pause" }
    }
    @objc private func addKF() { preview.addKeyframe() }
    @objc private func delKF() { preview.deleteNearestKeyframe() }
    @objc private func sizeChanged(_ s: NSSlider) { preview.setDiameter(CGFloat(s.doubleValue)) }
    @objc private func shapeChanged(_ s: NSSegmentedControl) { preview.setShape(circle: s.selectedSegment == 0) }
    @objc private func mirrorChanged(_ b: NSButton) { preview.setMirror(b.state == .on) }
    @objc private func saveTapped() { onSave?(preview.keyframes) }
    @objc private func exportTapped() {
        exportButton.isEnabled = false; exportButton.title = "Exporting…"
        onSave?(preview.keyframes)
        onExport?(preview.keyframes)
    }

    func present() { makeKeyAndOrderFront(nil) }
    func exportFinished() { exportButton.isEnabled = true; exportButton.title = "Export" }
}
