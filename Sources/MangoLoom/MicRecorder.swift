import AVFoundation

/// Captures the chosen microphone independently of the screen stream, via its
/// own `AVCaptureSession` bound to a specific device. This is the whole point:
/// audio-device topology changes (e.g. an iPhone Continuity mic appearing or
/// disappearing) can no longer interrupt the ScreenCaptureKit screen recording.
/// One audio file is written per segment; live buffers are also forwarded for
/// the silence-warning meter.
final class MicRecorder: NSObject, @unchecked Sendable, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let dataOutput = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "com.mangoloom.mic")

    private var writer: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var firstTime: Double?
    private var started = false   // writer session started at first buffer's PTS

    /// Forwarded for level metering (called on the mic queue).
    var onBuffer: ((CMSampleBuffer) -> Void)?

    var isRunning: Bool { session.isRunning }

    /// Configure + start the capture session for `deviceID` (or the default mic).
    func begin(deviceID: String?) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            queue.async {
                self.session.beginConfiguration()
                self.session.inputs.forEach { self.session.removeInput($0) }
                let device: AVCaptureDevice?
                if let deviceID, !deviceID.isEmpty {
                    device = AVCaptureDevice(uniqueID: deviceID)
                } else {
                    device = AVCaptureDevice.default(for: .audio)
                }
                guard let device, let input = try? AVCaptureDeviceInput(device: device),
                      self.session.canAddInput(input) else {
                    self.session.commitConfiguration()
                    cont.resume(returning: false)
                    return
                }
                self.session.addInput(input)
                if self.session.outputs.isEmpty, self.session.canAddOutput(self.dataOutput) {
                    self.dataOutput.setSampleBufferDelegate(self, queue: self.queue)
                    self.session.addOutput(self.dataOutput)
                }
                self.session.commitConfiguration()
                guard !self.session.outputs.isEmpty else { cont.resume(returning: false); return }
                if !self.session.isRunning { self.session.startRunning() }
                cont.resume(returning: self.session.isRunning)
            }
        }
    }

    /// Begin writing the next segment's audio to `url`.
    func startSegment(to url: URL) async -> Bool {
        await withCheckedContinuation { cont in
            queue.async { cont.resume(returning: self.prepareWriter(to: url)) }
        }
    }

    private func prepareWriter(to url: URL) -> Bool {
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .m4a) else { return false }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 48_000,
            AVEncoderBitRateKey: 128_000,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        self.firstTime = nil
        self.writer = writer
        self.writerInput = input
        self.started = false
        return true
    }

    /// A running capture session can still be disconnected or unavailable.
    /// Check for actual samples, including digital silence, before starting video.
    func waitForFirstSample() async -> Bool {
        for _ in 0..<60 {
            let ready = await withCheckedContinuation { continuation in
                queue.async {
                    continuation.resume(returning: self.started && self.writer?.status == .writing)
                }
            }
            if ready { return true }
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return false }
        }
        return false
    }

    /// Finalize the current segment file.
    func stopSegment() async -> Double? {
        await withCheckedContinuation { (cont: CheckedContinuation<Double?, Never>) in
            queue.async {
                guard let writer = self.writer else { cont.resume(returning: nil); return }
                let time = self.firstTime
                let hasSamples = self.started && writer.status == .writing
                if hasSamples { self.writerInput?.markAsFinished() }
                self.writer = nil
                self.writerInput = nil
                self.started = false
                if hasSamples {
                    writer.finishWriting { cont.resume(returning: writer.status == .completed ? time : nil) }
                } else {
                    if writer.status == .writing { writer.cancelWriting() }
                    cont.resume(returning: nil)
                }
            }
        }
    }

    /// Stop the session entirely (end of recording).
    func end() {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
            self.session.inputs.forEach { self.session.removeInput($0) }
            self.writer = nil
            self.writerInput = nil
            self.started = false
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        onBuffer?(sampleBuffer)
        appendSample(sampleBuffer)
    }

    /// Called serially on the capture queue, or synchronously by a file-backed source.
    func appendSample(_ sampleBuffer: CMSampleBuffer) {
        guard let writer, let input = writerInput, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        if !started {
            guard writer.status == .writing, input.isReadyForMoreMediaData else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if let clock = session.synchronizationClock {
                let host = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock())
                if host.isNumeric { firstTime = host.seconds }
            }
            if firstTime == nil { firstTime = CMClockGetTime(CMClockGetHostTimeClock()).seconds }
            writer.startSession(atSourceTime: pts)
            guard input.append(sampleBuffer) else { writer.cancelWriting(); return }
            started = true
            return
        }
        if writer.status == .writing, input.isReadyForMoreMediaData {
            input.append(sampleBuffer)
        }
    }
}
