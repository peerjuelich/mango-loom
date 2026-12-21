@preconcurrency import AVFoundation
import AppKit

/// Drives the live camera preview shown inside the bubble. The preview layer is
/// handed to the bubble window; this class only manages the capture session and
/// device switching. Camera files for standard and editable recordings are
/// independent of whether macOS draws the preview during a Space transition.
@MainActor
final class CameraManager: NSObject {
    let session = AVCaptureSession()
    let previewLayer = AVCaptureVideoPreviewLayer()
    private var currentInput: AVCaptureDeviceInput?
    private var mirrored = true
    private let sessionQueue = DispatchQueue(label: "com.mangoloom.camera.session")

    // Records the camera feed independently of the preview window.
    private let movieOutput = AVCaptureMovieFileOutput()
    private var recordContinuation: CheckedContinuation<URL?, Never>?
    private var recordingURL: URL?
    private var awaitingFinish = false
    private(set) var recordingStart: Double?

    override init() {
        super.init()
        session.sessionPreset = .high
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspectFill
    }

    /// Returns whether a camera input is now active.
    @discardableResult
    func selectCamera(id: String) -> Bool {
        if currentInput?.device.uniqueID == id { return true }
        session.beginConfiguration()
        if let currentInput {
            session.removeInput(currentInput)
            self.currentInput = nil
        }
        if !id.isEmpty,
           let device = AVCaptureDevice(uniqueID: id),
           let input = try? AVCaptureDeviceInput(device: device),
           session.canAddInput(input) {
            session.addInput(input)
            currentInput = input
        }
        session.commitConfiguration()
        applyMirror()
        // Do NOT auto-start the session here. It runs only while the camera bubble
        // is on screen (arming / recording); an idle app must never hold the camera
        // device, so another macOS user (or the iPhone as a Continuity Camera) can
        // grab it. If we're already live, keep running with the new input.
        return currentInput != nil
    }

    func setMirror(_ on: Bool) {
        mirrored = on
        applyMirror()
    }

    func startIfNeeded() {
        sessionQueue.async { [session] in
            if !session.isRunning { session.startRunning() }
        }
    }

    /// Wait for asynchronous camera startup before adding the movie output.
    func waitUntilRunning() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async { continuation.resume() }
        }
    }

    func stop() {
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }

    private func applyMirror() {
        guard let connection = previewLayer.connection else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        if connection.isVideoMirroringSupported {
            connection.isVideoMirrored = mirrored
        }
    }

    // MARK: Recording the camera to a file

    var isRecordingFile: Bool { movieOutput.isRecording }

    @discardableResult
    func startRecording(to url: URL) -> Bool {
        guard currentInput != nil, !awaitingFinish else { return false }
        recordingURL = nil
        if !session.outputs.contains(movieOutput), session.canAddOutput(movieOutput) {
            session.beginConfiguration()
            session.addOutput(movieOutput)
            session.commitConfiguration()
        }
        guard session.outputs.contains(movieOutput), movieOutput.connection(with: .video) != nil else { return false }
        // Record raw (un-mirrored); mirroring is applied later in the compositor.
        if let conn = movieOutput.connection(with: .video), conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = false
        }
        try? FileManager.default.removeItem(at: url)
        recordingURL = url
        recordingStart = BubbleTake.now
        awaitingFinish = true
        startIfNeeded()
        movieOutput.startRecording(to: url, recordingDelegate: self)
        return true
    }

    /// Stop and wait for the file to finalize; returns the URL (nil on failure).
    func stopRecording() async -> URL? {
        guard awaitingFinish else { return recordingURL }
        return await withCheckedContinuation { cont in
            recordContinuation = cont
            movieOutput.stopRecording()
        }
    }
}

extension CameraManager: AVCaptureFileOutputRecordingDelegate {
    @available(macOS 15.2, *)
    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo url: URL,
                                startPTS: CMTime, from connections: [AVCaptureConnection]) {
        Task { @MainActor in
            guard self.recordingURL == url, let clock = self.session.synchronizationClock else { return }
            let time = CMSyncConvertTime(startPTS, from: clock, to: CMClockGetHostTimeClock())
            if time.isNumeric { self.recordingStart = time.seconds }
        }
    }

    nonisolated func fileOutput(_ output: AVCaptureFileOutput,
                                didFinishRecordingTo outputFileURL: URL,
                                from connections: [AVCaptureConnection],
                                error: Error?) {
        Task { @MainActor in
            guard self.recordingURL == outputFileURL else { return }
            self.awaitingFinish = false
            let success = error == nil || (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
            if !success { self.recordingURL = nil }
            let cont = self.recordContinuation
            self.recordContinuation = nil
            // Drop the file output once done — leaving it attached costs resources
            // in every later (non-editable) session on this shared capture session.
            if self.session.outputs.contains(self.movieOutput) {
                self.session.beginConfiguration()
                self.session.removeOutput(self.movieOutput)
                self.session.commitConfiguration()
            }
            cont?.resume(returning: success ? outputFileURL : nil)
        }
    }
}
