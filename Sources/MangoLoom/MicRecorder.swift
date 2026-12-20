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
                let device = (deviceID.flatMap { AVCaptureDevice(uniqueID: $0) })
                    ?? AVCaptureDevice.default(for: .audio)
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
                if !self.session.isRunning { self.session.startRunning() }
                cont.resume(returning: true)
            }
        }
    }

    /// Begin writing the next segment's audio to `url`.
    func startSegment(to url: URL) {
        queue.async {
            try? FileManager.default.removeItem(at: url)
            guard let writer = try? AVAssetWriter(outputURL: url, fileType: .m4a) else { return }
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 1,
                AVSampleRateKey: 48_000,
                AVEncoderBitRateKey: 128_000,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { return }
            writer.add(input)
            self.writer = writer
            self.writerInput = input
            self.started = false
        }
    }

    /// Finalize the current segment file.
    func stopSegment() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                guard let writer = self.writer else { cont.resume(); return }
                self.writerInput?.markAsFinished()
                self.writer = nil
                self.writerInput = nil
                self.started = false
                if writer.status == .writing {
                    writer.finishWriting { cont.resume() }
                } else {
                    cont.resume()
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
        guard let writer, let input = writerInput, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        if !started {
            if writer.status == .unknown {
                writer.startWriting()
                writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            }
            started = true
        }
        if writer.status == .writing, input.isReadyForMoreMediaData {
            input.append(sampleBuffer)
        }
    }
}
