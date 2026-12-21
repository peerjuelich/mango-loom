import SwiftUI
import AVFoundation

/// Lightweight, value-type description of a capture device so SwiftUI views
/// can bind to a stable `id` without retaining an `AVCaptureDevice`.
struct CaptureDeviceInfo: Identifiable, Hashable {
    let id: String      // AVCaptureDevice.uniqueID
    let name: String
    /// True for a mic connected over wired USB (e.g. into a USB-C port) — as
    /// opposed to Bluetooth/wireless or the built-in mic. Unused for cameras.
    var isWiredUSB: Bool = false
}

enum BubbleSize: String, CaseIterable, Identifiable {
    case small, medium, large
    var id: String { rawValue }
    var diameter: CGFloat {
        switch self {
        case .small:  return 130
        case .medium: return 190
        case .large:  return 260
        }
    }
    var label: String { rawValue.capitalized }
}

enum BubbleShape: String, CaseIterable, Identifiable {
    case circle, rounded
    var id: String { rawValue }
    var label: String { self == .circle ? "Circle" : "Rounded" }
}

enum BubbleCorner: String, CaseIterable, Identifiable {
    case bottomLeft, bottomRight, topLeft, topRight
    var id: String { rawValue }
    var label: String {
        switch self {
        case .bottomLeft:  return "Bottom Left"
        case .bottomRight: return "Bottom Right"
        case .topLeft:     return "Top Left"
        case .topRight:    return "Top Right"
        }
    }
}

enum CaptureMode: String, CaseIterable, Identifiable {
    case fullScreen, area
    var id: String { rawValue }
    var label: String { self == .fullScreen ? "Full Screen" : "Selected Area" }
}

/// A user-selected capture rectangle. `rect` is in the display's local
/// coordinate space using a top-left origin, measured in points.
struct CaptureRegion: Equatable {
    let displayID: CGDirectDisplayID
    let rect: CGRect
    func fits(display: CGDirectDisplayID, width: Int, height: Int) -> Bool {
        displayID == display && rect.width >= 16 && rect.height >= 16 &&
            CGRect(x: 0, y: 0, width: width, height: height).contains(rect)
    }
    var label: String { "\(Int(rect.width)) × \(Int(rect.height))" }
}

enum RecordingPhase {
    case idle        // not recording
    case recording   // actively capturing
    case paused      // captured so far is held; can continue, redo, or save
}

enum RecordingQuality: String, CaseIterable, Identifiable {
    case standard, high, best
    var id: String { rawValue }
    var label: String {
        switch self {
        case .standard: return "Standard"
        case .high:     return "High"
        case .best:     return "Best"
        }
    }
    /// Frames per second — always at least 60.
    var fps: Int { 60 }
    /// Prefer HEVC (better quality per bit). Forced on for 4K-class output.
    var preferHEVC: Bool { self != .standard }
    var detail: String {
        switch self {
        case .standard: return "Native resolution · 60 fps · H.264 where possible"
        case .high:     return "Native resolution · 60 fps · HEVC preferred"
        case .best:     return "Native resolution · 60 fps · HEVC preferred"
        }
    }
}

/// Single source of truth shared between the SwiftUI control panel and the
/// AppKit controllers. Mutations to most properties fan out to the controllers
/// through the callback closures, which `AppDelegate` wires up at launch.
@MainActor
final class AppModel: ObservableObject {
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        notesText = defaults.string(forKey: "recordingNotes") ?? ""
        quality = defaults.string(forKey: "recordingQuality").flatMap(RecordingQuality.init) ?? .high
        let audio = defaults.object(forKey: "captureSystemAudio") as? Bool ?? true
        systemAudioDefault = audio
        systemAudioEnabled = audio
    }

    @Published var isSwitching = false
    var requestOptions: (() -> Void)?

    // Devices
    @Published var cameras: [CaptureDeviceInfo] = []
    @Published var mics: [CaptureDeviceInfo] = []
    @Published var selectedCameraID: String = "" { didSet { onCameraChange?(selectedCameraID) } }
    @Published var selectedMicID: String = ""
    var manuallyPickedMic = false

    func chooseMicrophone(_ id: String) {
        manuallyPickedMic = true
        selectedMicID = id
    }

    func chooseCamera(_ id: String) {
        if !id.isEmpty { selectedCameraID = id }
        bubbleEnabled = !id.isEmpty
    }
    /// True when macOS camera access is off for the app — so we can explain the
    /// empty camera list (incl. a missing iPhone/Continuity camera) instead of
    /// silently showing "No camera".
    @Published var cameraAccessDenied = false
    /// macOS microphone access is off → recordings have no voice; say so.
    @Published var micAccessDenied = false
    /// Screen Recording permission missing → nothing can be recorded; say so
    /// with a button to the right System Settings pane.
    @Published var screenAccessMissing = false
    var openMicSettings: (() -> Void)?
    var openScreenSettings: (() -> Void)?

    // Capture area
    @Published var captureMode: CaptureMode = .fullScreen {
        didSet {
            if captureMode == .fullScreen { captureRegion = nil }
            onCaptureModeChange?(captureMode)
        }
    }
    @Published var captureRegion: CaptureRegion?

    func dismissCaptureArea() {
        guard captureMode == .area, !isStarting, !isActive else { return }
        // A pending Start must not silently expand from the chosen area to the whole screen.
        if armed { requestCancelArm?() }
        captureMode = .fullScreen
    }

    // Meeting mode: record the meeting (screen + system audio + mic), no camera bubble.
    @Published var meetingMode = false { didSet { onMeetingModeChange?(meetingMode) } }

    // Quality
    @Published var quality: RecordingQuality = .high {
        didSet { defaults.set(quality.rawValue, forKey: "recordingQuality") }
    }

    // Audio
    @Published var systemAudioEnabled = true
    @Published var systemAudioDefault = true {
        didSet {
            defaults.set(systemAudioDefault, forKey: "captureSystemAudio")
            if !isActive && !meetingMode { systemAudioEnabled = systemAudioDefault }
        }
    }

    // Bubble
    @Published var bubbleEnabled = true        { didSet { onBubbleEnabledChange?(bubbleEnabled) } }
    @Published var bubbleSize: BubbleSize = .medium   { didSet { onBubbleLayoutChange?() } }
    @Published var bubbleShape: BubbleShape = .circle { didSet { onBubbleLayoutChange?() } }
    @Published var bubbleCorner: BubbleCorner = .bottomRight { didSet { onBubbleLayoutChange?() } }
    @Published var mirrorCamera = true         { didSet { onMirrorChange?(mirrorCamera) } }
    /// Record a clean screen + separate camera so the bubble can be repositioned
    /// in the editor afterwards (single take, no pause).
    @Published var editableMode = false
    @Published var isEditableSession = false
    var shouldRecordEditable: Bool {
        editableMode && !meetingMode && bubbleEnabled && !selectedCameraID.isEmpty && !cameraAccessDenied
    }

    // Presenter / teleprompter: the camera fills the screen (talking-head), a hidden
    // teleprompter scrolls the script (never recorded), and you can flip to showing
    // your screen mid-recording and back.
    @Published var presenterScript = ""
    @Published var presenterShowingScreen = false      // false = your face fills the frame
    @Published var teleprompterRunning = false
    // Speed/size apply LIVE — adjustable from the app mid-session.
    @Published var teleprompterSpeed: Double = 1.0     { didSet { onTeleprompterSettingChange?() } }
    @Published var teleprompterFontSize: Double = 34   { didSet { onTeleprompterSettingChange?() } }

    // Notes
    @Published var notesVisible = false        { didSet { onNotesVisibleChange?(notesVisible) } }
    @Published var notesText = "" {
        didSet { defaults.set(notesText, forKey: "recordingNotes") }
    }

    // Recording state
    @Published var phase: RecordingPhase = .idle
    @Published var isStarting = false
    @Published var isSaving = false
    @Published var cameraProgress: Double?
    /// Camera bubble is shown for positioning, but capture hasn't started yet.
    @Published var armed = false
    @Published var elapsed: TimeInterval = 0
    @Published var clipCount = 0          // number of finished clips this session
    @Published var statusMessage = "Ready"
    @Published var captureStalled = false   // capture running but producing no frames
    @Published var lastRecordingURL: URL?

    var isRecording: Bool { phase == .recording }
    var isPaused: Bool { phase == .paused }
    var isActive: Bool { phase != .idle }
    var wantsCameraBubble: Bool { bubbleEnabled && (armed || isStarting || isActive) }

    // Wired by AppDelegate
    var onCameraChange: ((String) -> Void)?
    var onMirrorChange: ((Bool) -> Void)?
    var onBubbleEnabledChange: ((Bool) -> Void)?
    var onBubbleLayoutChange: (() -> Void)?
    var onNotesVisibleChange: ((Bool) -> Void)?
    var onCaptureModeChange: ((CaptureMode) -> Void)?
    var onMeetingModeChange: ((Bool) -> Void)?
    var refreshDevices: (() -> Void)?          // re-scan cameras/mics (e.g. iPhone just connected)
    var openCameraSettings: (() -> Void)?      // open System Settings → Privacy → Camera
    var requestSelectArea: (() -> Void)?
    var requestHide: (() -> Void)?
    var requestArm: (() -> Void)?          // show the bubble to position it before recording
    var requestCancelArm: (() -> Void)?    // cancel positioning, hide the bubble
    var requestStart: (() -> Void)?        // actually begin capture
    var requestPause: (() -> Void)?
    var requestResume: (() -> Void)?       // continue with the next clip
    var requestRetake: (() -> Void)?       // re-record the last clip (replaces it)
    var requestFinish: (() -> Void)?       // merge all clips → one video
    var requestDiscardAll: (() -> Void)?   // abandon the whole session
    var revealLastRecording: (() -> Void)?
    var openLibrary: (() -> Void)?         // show the recordings library
    var checkForUpdates: (() -> Void)?     // manual update check
    var onTeleprompterSettingChange: (() -> Void)?    // live speed/size updates
    var requestStartPresenter: (() -> Void)?          // begin a full-screen presenter recording
    var requestTogglePresenterView: (() -> Void)?     // flip face <-> screen mid-recording
    var requestTeleprompterPlayPause: (() -> Void)?
    var requestTeleprompterRestart: (() -> Void)?

    var elapsedString: String {
        let total = Int(elapsed)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    var areaSummary: String {
        switch captureMode {
        case .fullScreen: return "Entire screen"
        case .area:       return captureRegion?.label ?? "Not selected yet"
        }
    }
}
