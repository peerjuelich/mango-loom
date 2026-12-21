import ScreenCaptureKit
import AVFoundation
import AppKit

enum RecordingError: LocalizedError {
    case noDisplay
    case areaUnavailable
    case cannotExcludeOverlays
    case exportFailed
    var errorDescription: String? {
        switch self {
        case .cannotExcludeOverlays: return "Couldn’t hide notes and recording controls. Reopen Mango Loom and try again."
        case .areaUnavailable: return "The selected display or area changed. Select the area again."
        case .noDisplay:    return "No display available to record."
        case .exportFailed: return "Couldn't assemble the recording."
        }
    }
}

/// Preserve separate microphone and system tracks through editing. Each input
/// can start late or end early, so insert only the audio actually present.
struct RecordingAudio {
    private var tracks: [AVMutableCompositionTrack] = []

    mutating func append(_ asset: AVAsset, range: CMTimeRange, to composition: AVMutableComposition,
                         at offset: CMTime) async throws {
        let inputs = try await asset.loadTracks(withMediaType: .audio)
        for (index, source) in inputs.enumerated() {
            if index == tracks.count {
                guard let track = composition.addMutableTrack(withMediaType: .audio,
                        preferredTrackID: kCMPersistentTrackID_Invalid) else { throw RecordingError.exportFailed }
                tracks.append(track)
            }
            let overlap = CMTimeRangeGetIntersection(range, otherRange: try await source.load(.timeRange))
            guard overlap.isValid, !overlap.isEmpty else { continue }
            try tracks[index].insertTimeRange(overlap, of: source, at: offset + (overlap.start - range.start))
        }
    }
}

/// Parameters captured at the start of a session and reused for every segment
/// (each pause/continue produces a new segment).
struct SegmentParams {
    let micID: String?
    let systemAudio: Bool
    let bubbleEnabled: Bool
    let region: CaptureRegion?
    let quality: RecordingQuality
    var editable: Bool = false   // record a clean screen (bubble captured separately)
    /// False when macOS microphone access is off: record screen (+ system
    /// audio) without the mic instead of failing the whole recording.
    var captureMic: Bool = true
}

/// Records the screen with ScreenCaptureKit. Pausing finalizes the current
/// segment; continuing starts a new one; finishing stitches all segments into a
/// single file (losslessly when possible). The capture filter excludes our own
/// windows. Standard camera recordings composite the face from a separate feed.
@MainActor
final class RecordingController: NSObject, SCStreamDelegate, SCRecordingOutputDelegate {
    /// A file-backed capture source lets integration tests drive the real
    /// recording lifecycle without starting hardware or using personal folders.
    struct FileCapture {
        let staging: URL
        let destination: URL
        var availableBytes: () -> Int64 = { .max }
        let writeSegment: (SegmentParams, URL) async throws -> Void
    }

    private let fileCapture: FileCapture?
    init(fileCapture: FileCapture? = nil) {
        self.fileCapture = fileCapture
        super.init()
    }

    private var destination: URL { fileCapture?.destination ?? RecordingsLibrary.outputFolder }
    private var availableBytes: Int64 { fileCapture?.availableBytes() ?? Self.freeDiskBytes() }
    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var activity: NSObjectProtocol?
    private var isStopping = false

    private(set) var phase: RecordingPhase = .idle
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var transitioning = false {
        didSet {
            if !transitioning {
                let waiting = finishWaiters
                finishWaiters.removeAll()
                for continuation in waiting { continuation.resume() }
            }
        }
    }
    private(set) var isSaving = false
    var canStart: Bool { phase == .idle && !transitioning && !isSaving }
    var onSavingChanged: ((Bool) -> Void)?
    var onCameraProgress: ((Double?) -> Void)?
    private(set) var rejectedRetake = false
    private var params: SegmentParams?
    private var sessionDir: URL?
    private var segments: [URL] = []
    private var currentSegmentURL: URL?
    private var segmentCounter = 0
    private var interruptRecoveryCount = 0   // auto-resume attempts after a system stop
    private var diskMonitor: Task<Void, Never>?

    // Microphone, captured separately so audio-device changes can't kill the
    // screen stream. Only used when system audio is off (the common case).
    private let micRecorder = MicRecorder()
    private var separateMic = false
    private var currentMicURL: URL?
    private var micForSegment: [URL: URL] = [:]   // screen segment URL → mic audio URL

    /// True while the mic is recorded independently of the screen stream.
    var usesSeparateMic: Bool { separateMic }

    /// Refuse to start a recording with less than this much free space.
    static let minStartBytes: Int64 = 200 * 1024 * 1024   // 200 MB
    /// Stop and save (auto-finish) once free space drops to this — before the
    /// disk actually fills up and the OS kills the capture outright.
    private static let lowDiskBytes: Int64 = 200 * 1024 * 1024   // 200 MB

    private let outputQueue = DispatchQueue(label: "com.mangoloom.scstream.output")
    nonisolated(unsafe) private var sawScreenFrame = false
    nonisolated(unsafe) private var micQuietAccum: Double = 0
    nonisolated(unsafe) private var micSilent = false

    /// Fired when the microphone goes silent / picks sound back up during a recording.
    var onMicSilent: ((Bool) -> Void)?
    /// Fired when capture starts but no video frames arrive — a silent non-recording.
    var onCaptureStalled: (() -> Void)?

    /// Preview window used for presenter mode or when a camera track is unavailable.
    var bubbleWindowNumber: Int?
    var startBubble: ((URL, SegmentParams) -> BubbleTake?)?
    private(set) var currentBubble: BubbleTake?
    private var bubbles: [URL: BubbleTake] = [:]
    private weak var timingStream: SCStream?

    private func prepareBubble(for screen: URL, params: SegmentParams) {
        guard params.bubbleEnabled, !params.editable else { return }
        let cameraURL = screen.deletingLastPathComponent().appendingPathComponent(".camera-\(UUID()).mov")
        currentBubble = startBubble?(cameraURL, params)
    }

    /// Render only after the user finishes, so Pause and Continue stay quick.
    /// Replace the clean segment only after verifying the composited movie.
    private func renderBubbles(_ clips: [URL], quality: RecordingQuality) async -> Bool {
        var complete = true
        defer { onCameraProgress?(nil) }
        for (index, clip) in clips.enumerated() {
            guard let take = bubbles.removeValue(forKey: clip) else { continue }
            let result = clip.deletingLastPathComponent().appendingPathComponent(".render-\(UUID()).mov")
            defer {
                take.remove()
                try? FileManager.default.removeItem(at: result)
            }
            do {
                guard availableBytes > Int64(Self.fileSize(clip)) + Self.lowDiskBytes else {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                onCameraProgress?(Double(index) / Double(clips.count))
                try await take.render(over: clip, to: result, quality: quality) { [weak self] fraction in
                    self?.onCameraProgress?((Double(index) + fraction) / Double(clips.count))
                }
                guard await Self.validate(result).ok, rename(result.path, clip.path) == 0 else {
                    throw RecordingError.exportFailed
                }
            } catch {
                complete = false
                Log.write("CAMERA composition failed, preserving screen: \(Self.describe(error))")
            }
        }
        return complete
    }

    /// (phase, statusMessage)
    var onPhaseChange: ((RecordingPhase, String) -> Void)?
    /// Fired when a finished file has been written (nil if nothing was recorded).
    var onFinished: ((URL?) -> Void)?

    // MARK: Public control

    func start(_ p: SegmentParams) async {
        guard canStart else {
            // Fire the callback so the UI can never get stuck with isStarting=true.
            Log.write("start ignored — phase=\(phase)")
            onPhaseChange?(phase, "Already recording")
            return
        }
        // 4K/60 fills disk fast — a full disk makes the system kill the stream
        // mid-recording. Refuse up front with a clear reason instead.
        if let message = Self.lowDiskStartMessage(free: availableBytes) {
            onPhaseChange?(.idle, message)
            return
        }
        transitioning = true
        defer { transitioning = false }
        segments = []
        segmentCounter = 0
        interruptRecoveryCount = 0
        micForSegment = [:]
        params = p
        sessionDir = Self.makeSessionDir(in: fileCapture?.staging ?? RecordingsLibrary.folder)

        // Use in-stream audio so a single take can be moved without a second copy.
        replacingLast = false
        separateMic = false
        Log.write("mic in-stream (single-file capture, no post-mux)")

        await startSegment(p)
        if stream != nil { startDiskMonitor() }   // watch free space for the whole session
    }

    func pause() async {
        guard phase == .recording, !transitioning else { return }
        transitioning = true
        defer { transitioning = false }
        await stopCurrentStream()
        phase = .paused
        onPhaseChange?(.paused, rejectedRetake ? "Retake failed. The previous clip is still saved." : "Paused")
    }

    func resume() async {
        guard phase == .paused, !transitioning, let params else { return }
        transitioning = true
        defer { transitioning = false }
        await startSegment(params)
    }

    /// Re-record the most recent clip: drop the last finished clip and start a
    /// new one in its place. Earlier clips are kept.
    func retakeLast() async {
        guard phase == .paused, !transitioning, let params else { return }
        transitioning = true
        defer { transitioning = false }
        // Keep the original until we have a playable replacement, including
        // when permissions or a disconnected display prevent starting.
        replacingLast = !segments.isEmpty
        await startSegment(params)
        if phase != .recording { replacingLast = false }
    }

    private(set) var replacingLast = false
    var clipCount: Int { segments.count - (replacingLast ? 1 : 0) }

    /// Stop and assemble everything captured so far into one file.
    func finish() async {
        // A stop pressed while pausing or reconnecting must still take effect.
        let session = sessionDir
        while transitioning {
            await withCheckedContinuation { finishWaiters.append($0) }
        }
        guard phase != .idle, session == sessionDir else { return }
        transitioning = true
        defer { transitioning = false }
        stopDiskMonitor()
        if phase == .recording { await stopCurrentStream() }
        await assemble(interrupted: false)
    }

    /// Merge the captured clips into the final video and report the result.
    /// `interrupted` = the recording was stopped by the system (not the user),
    /// so we salvage what we have and say so.
    private func assemble(interrupted: Bool) async {
        isSaving = true
        onSavingChanged?(true)
        defer {
            isSaving = false
            onSavingChanged?(false)
        }
        stopDiskMonitor()
        // Only keep segments whose file actually exists and has data — guards
        // against phantom/empty segments (e.g. from a mid-recording re-bind).
        let segs = segments.filter { Self.fileHasData($0) }
        let quality = params?.quality ?? .high
        phase = .idle
        params = nil
        Log.write("ASSEMBLE segments=\(segments.count) valid=\(segs.count) interrupted=\(interrupted)")
        onPhaseChange?(.idle, segs.isEmpty ? "Ready" : "Saving…")

        guard !segs.isEmpty else {
            onPhaseChange?(.idle, interrupted
                ? "Stopped by the system before anything was recorded — nothing was saved. Try again; if it keeps happening, check Screen Recording in System Settings ▸ Privacy & Security."
                : "Nothing was captured, so nothing was saved. Record for at least a second and try again; if it stays empty, check Screen Recording in System Settings ▸ Privacy & Security.")
            onFinished?(nil); cleanupSession(preserveRemaining: true); return
        }
        let cameraOK = await renderBubbles(segs, quality: quality)
        // Merging writes a full second copy of the footage; if the disk can't fit
        // that, don't risk it — keep the clips (an instant move) so nothing is lost.
        let totalBytes = segs.reduce(Int64(0)) { $0 + Int64(Self.fileSize($1)) }
        let free = availableBytes
        let canMerge = free > totalBytes + 1_200_000_000
        let finalURL = Self.unusedURL(Self.makeOutputURL(in: destination))
        let wasMove = (segs.count == 1 && !separateMic)
        do {
            if wasMove {
                try FileManager.default.moveItem(at: segs[0], to: finalURL)   // instant, no extra space
            } else if canMerge {
                if separateMic { try await composeWithMic(segs, to: finalURL) }   // mux the separate mic in
                else { try await merge(segs, to: finalURL) }
            } else {
                throw RecordingError.exportFailed                                 // → salvage below
            }
            // Never hand back a broken recording silently: verify it actually plays.
            let v = await Self.validate(finalURL)
            Log.write("OUTPUT \(v.ok ? "verified" : "INVALID") — \(v.info)")
            if !v.ok && wasMove {
                onFinished?(finalURL)
                onPhaseChange?(.idle, "Saved \(finalURL.lastPathComponent), but it may be damaged. Check playback in Library.")
                cleanupSession(preserveRemaining: true)
                return
            }
            if !v.ok {
                try? FileManager.default.removeItem(at: finalURL)   // bad export — keep the raw clips instead
                throw RecordingError.exportFailed
            }
            segments = []
            onFinished?(finalURL)
            // Name the file in the status so there's clear feedback without a popup.
            onPhaseChange?(.idle, !cameraOK
                ? "Screen saved. The camera could not be included in every clip. Check playback in Library."
                : interrupted
                ? "Saved (recording was interrupted) — \(finalURL.lastPathComponent). Preview it in Library."
                : "Saved to Downloads — \(finalURL.lastPathComponent). Preview, Save as MP4 or share it in Library.")
            Log.write("SAVE ok — \(segs.count) segment(s) → \(finalURL.lastPathComponent)")
        } catch {
            // Couldn't merge (disk full / export error). NEVER discard the take —
            // keep every clip in the library as playable parts. It's a move, so it
            // works even with a full disk; the next launch also rescues leftovers.
            let saved = Self.salvageToLibrary(segs, mic: micForSegment, destination: destination)
            segments = []
            Log.write("SAVE could-not-merge (\(canMerge ? Self.describe(error) : "disk too full free=\(free) need≈\(totalBytes)")) — kept \(saved.count) clip(s)")
            onFinished?(saved.first)
            cleanupSession(preserveRemaining: true)
            let incomplete = saved.count != segs.count
            onPhaseChange?(.idle, incomplete
                ? "Saved \(saved.count) of \(segs.count) clips. Unsaved clips remain in Movies/Mango Loom. Check Downloads access and free space, then reopen the app to retry."
                : "Saved \(saved.count) clip(s) separately in your Library.")
            return
        }
        cleanupSession()
    }

    /// Throw away everything captured so far (used for "Start over").
    func discard() async {
        guard !transitioning, phase != .idle else { return }
        transitioning = true
        defer { transitioning = false }
        stopDiskMonitor()
        if currentSegmentURL != nil { await stopCurrentStream() }
        segments = []
        params = nil
        phase = .idle
        cleanupSession()
        onPhaseChange?(.idle, "Ready")
    }

    // MARK: Segment lifecycle

    private func startSegment(_ p: SegmentParams) async {
        guard stream == nil else {
            Log.write("startSegment ignored — a stream is already live")
            onPhaseChange?(phase, "Recording…")   // never leave the UI stuck mid-transition
            return
        }
        rejectedRetake = false
        do {
            if let fileCapture, let sessionDir {
                segmentCounter += 1
                let url = sessionDir.appendingPathComponent("segment-\(segmentCounter).mov")
                prepareBubble(for: url, params: p)
                try await fileCapture.writeSegment(p, url)
                currentSegmentURL = url
                phase = .recording
                onPhaseChange?(.recording, "Recording…")
                return
            }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let display: SCDisplay
            if let region = p.region {
                guard let match = content.displays.first(where: { $0.displayID == region.displayID }),
                      region.fits(display: match.displayID, width: match.width, height: match.height) else {
                    throw RecordingError.areaUnavailable
                }
                display = match
            } else if let main = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) {
                display = main                 // record the active (main) display, not just the first
            } else if let first = content.displays.first {
                display = first
            } else {
                throw RecordingError.noDisplay
            }

            segmentCounter += 1
            let url = (sessionDir ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent("segment-\(segmentCounter).mov")
            currentSegmentURL = url
            let myPID = getpid()
            let myApp = content.applications.first { $0.processID == myPID }
            var exceptions: [SCWindow] = []
            guard let myApp else { throw RecordingError.cannotExcludeOverlays }
            prepareBubble(for: url, params: p)
            // Exclude the preview when the camera has its own track. Presenter
            // mode and cameras without movie output still use the window path.
            if currentBubble == nil, p.bubbleEnabled, !p.editable, let num = bubbleWindowNumber,
               let bubble = content.windows.first(where: { $0.windowID == CGWindowID(num) }) {
                exceptions.append(bubble)
            }
            let filter = SCContentFilter(display: display, excludingApplications: [myApp], exceptingWindows: exceptions)

            let config = SCStreamConfiguration()
            let scale = Self.scaleFactor(for: display.displayID)
            if let region = p.region {
                config.sourceRect = region.rect.integral
                config.width = Self.even(region.rect.width * scale)
                config.height = Self.even(region.rect.height * scale)
            } else {
                // Full screen: capture at NATIVE pixels. Don't upscale a smaller
                // display to a forced 4K — it adds no detail and multiplies file
                // size, filling the disk (and disk pressure is what makes the system
                // kill the stream). Native retina is already high quality.
                config.width = Self.even(CGFloat(display.width) * scale)
                config.height = Self.even(CGFloat(display.height) * scale)
            }
            config.showsCursor = false
            config.captureResolution = .best
            // Tag the capture as sRGB so the recording isn't brightened / washed
            // out vs. what's shown on screen (default SCK output lacks a color tag).
            config.colorSpaceName = CGColorSpace.sRGB
            config.queueDepth = 8
            // Always at least 60 fps.
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(60, p.quality.fps)))
            config.capturesAudio = p.systemAudio
            config.sampleRate = 48_000
            config.channelCount = 2
            // When the mic is recorded separately, keep it out of the screen
            // stream entirely so device changes can't interrupt the capture.
            config.captureMicrophone = !separateMic && p.captureMic
            if !separateMic, p.captureMic, let micID = p.micID, !micID.isEmpty {
                config.microphoneCaptureDeviceID = micID
            }

            let recConfig = SCRecordingOutputConfiguration()
            recConfig.outputURL = url
            recConfig.outputFileType = .mov
            // H.264 maxes out around 9.4 MP; 4K-class frames on non-16:9 screens
            // exceed that, so use HEVC when needed (also better quality per bit).
            let exceedsH264 = config.width * config.height > 9_400_000
            let useHEVC = (p.quality.preferHEVC || exceedsH264)
                && recConfig.availableVideoCodecTypes.contains(.hevc)
            recConfig.videoCodecType = useHEVC ? .hevc : .h264

            Log.write("SEGMENT \(segmentCounter) start \(config.width)x\(config.height)@60 codec=\(useHEVC ? "HEVC" : "H264") → \(url.lastPathComponent)")

            let recOutput = SCRecordingOutput(configuration: recConfig, delegate: self)
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addRecordingOutput(recOutput)
            sawScreenFrame = false
            micQuietAccum = 0; micSilent = false
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: outputQueue)
            if !separateMic, p.captureMic {
                try? stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: outputQueue)
            }

            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                reason: "Mango Loom screen recording")   // display sleep stops the stream

            timingStream = stream
            currentBubble?.screenStart = BubbleTake.now
            try await stream.startCapture()
            self.stream = stream
            self.recordingOutput = recOutput
            if separateMic {
                let micURL = (sessionDir ?? FileManager.default.temporaryDirectory)
                    .appendingPathComponent("mic-\(segmentCounter).m4a")
                currentMicURL = micURL
                micRecorder.startSegment(to: micURL)
            }
            phase = .recording
            onPhaseChange?(.recording, "Recording…")
            Log.write("SEGMENT \(segmentCounter) capture STARTED (separateMic=\(separateMic), micStarted=\(!separateMic || currentMicURL != nil))")
            startFrameWatchdog(for: segmentCounter)
        } catch {
            timingStream = nil
            await currentBubble?.stop()
            currentBubble?.remove()
            currentBubble = nil
            Log.write("SEGMENT \(segmentCounter) START FAILED: \(Self.describe(error))")
            stream = nil
            recordingOutput = nil
            currentSegmentURL = nil
            endActivity()
            replacingLast = false
            phase = segments.isEmpty ? .idle : .paused
            let msg = (error as NSError).code == -3801
                ? "Screen Recording is off for Mango Loom — turn it on in System Settings ▸ Privacy & Security ▸ Screen Recording, then record again."
                : "Couldn't start: \(Self.describe(error))"
            onPhaseChange?(phase, msg)
        }
    }

    /// If no screen frames arrive shortly after capture starts, the recording is
    /// silently producing nothing (revoked Screen Recording permission, an asleep
    /// display, or fully-excluded content). Make that loud rather than lose a take.
    private func startFrameWatchdog(for segment: Int) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard self.stream != nil, self.phase == .recording, self.segmentCounter == segment else { return }
            if self.sawScreenFrame {
                Log.write("WATCHDOG segment \(segment): frames OK")
            } else {
                Log.write("WATCHDOG segment \(segment): NO screen frames after 4s — NOT capturing (Screen Recording permission? display asleep? content excluded?)")
                self.onCaptureStalled?()
                self.onPhaseChange?(.recording, "⚠︎ Not capturing — check Screen Recording permission in System Settings")
            }
        }
    }

    private func stopCurrentStream() async {
        if fileCapture != nil {
            await finalizeCurrentSegment()
            return
        }
        guard let stream else { return }
        isStopping = true
        do { try await stream.stopCapture() }
        catch { Log.write("stopCapture error: \(Self.describe(error))") }
        self.stream = nil
        self.recordingOutput = nil
        endActivity()
        isStopping = false
        await finalizeCurrentSegment()
    }

    /// Finalize the screen, camera and optional microphone together on stop or interruption.
    private func finalizeCurrentSegment() async {
        var micURL: URL?
        if separateMic, let m = currentMicURL {
            await micRecorder.stopSegment()
            currentMicURL = nil
            await Self.waitUntilFinalized(m)
            micURL = m
        }
        timingStream = nil
        let take = currentBubble
        currentBubble = nil
        await take?.stop()
        guard let url = currentSegmentURL else { take?.remove(); return }
        currentSegmentURL = nil
        // SCRecordingOutput finalizes the file (moov atom) asynchronously after
        // stopCapture returns — at 4K/HEVC this can take a moment. Wait for the
        // file to settle before moving/merging it, or we hit "file not found".
        if fileCapture == nil { await Self.waitUntilFinalized(url) }
        if replacingLast {
            replacingLast = false
            guard await Self.validate(url).ok, take == nil || take?.cameraStart != nil else {
                take?.remove()
                Log.write("RETAKE invalid replacement, keeping the previous clip")
                rejectedRetake = true
                return
            }
            if let last = segments.popLast() {
                bubbles.removeValue(forKey: last)?.remove()
                try? FileManager.default.removeItem(at: last)
                if let mic = micForSegment.removeValue(forKey: last) { try? FileManager.default.removeItem(at: mic) }
            }
        }
        if Self.fileHasData(url) {
            segments.append(url)
            bubbles[url] = take
            if let m = micURL, Self.fileHasData(m) { micForSegment[url] = m }
        } else {
            take?.remove()
            Log.write("segment \(url.lastPathComponent) empty/missing after stop — skipped")
            if let m = micURL { try? FileManager.default.removeItem(at: m) }
        }
    }

    /// True if the file exists and is non-trivial (a real recorded segment).
    nonisolated static func fileSize(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
    }
    nonisolated static func fileHasData(_ url: URL) -> Bool { fileSize(url) > 1024 }

    /// Poll until the file exists with a stable (no longer growing) size, or time out (~6 s).
    nonisolated static func waitUntilFinalized(_ url: URL) async {
        var last = -1
        for _ in 0 ..< 60 {
            let size = fileSize(url)
            if size > 1024, size == last { return }   // stable, non-trivial → finalized
            last = size
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Confirm a just-written recording actually plays: a real video track and a
    /// finite, non-trivial duration. Catches a silently-damaged export/mux.
    nonisolated static func validate(_ url: URL) async -> (ok: Bool, info: String) {
        let asset = AVURLAsset(url: url)
        let dur = (try? await asset.load(.duration))?.seconds ?? 0
        let vids = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        let auds = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let bytes = fileSize(url)
        // Small static screen captures can be only a few kilobytes.
        var ok = false
        if dur.isFinite, dur > 0, !vids.isEmpty, bytes > 0 {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.maximumSize = CGSize(width: 160, height: 90)
            ok = (try? await generator.image(at: CMTime(seconds: dur / 2, preferredTimescale: 600))) != nil
        }
        return (ok, "dur=\(String(format: "%.1f", dur))s video=\(vids.count) audio=\(auds.count) bytes=\(bytes)")
    }

    private func endActivity() {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    // MARK: Disk space

    /// Free bytes on the volume where recordings are written.
    nonisolated static func freeDiskBytes() -> Int64 {
        let url = RecordingsLibrary.folder
        // Use the ACTUAL available capacity, not ...ForImportantUsage: the latter
        // includes purgeable space and over-reports on a near-full disk, which let a
        // doomed save proceed and truncate the file.
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let bytes = v.volumeAvailableCapacity {
            return Int64(bytes)
        }
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
        return (attrs?[.systemFreeSize] as? Int64) ?? .max
    }

    /// nil if there's enough room to start; otherwise the status message to show.
    /// Exposed so the UI can check this BEFORE revealing the camera bubble —
    /// checking only inside `start()` meant a blocked start flashed the bubble
    /// open (armed → isStarting) and immediately shut (isStarting reset to
    /// false on the failure callback), which read as "the camera widget keeps
    /// closing whenever I hit record."
    static func lowDiskStartMessage(free: Int64 = RecordingController.freeDiskBytes()) -> String? {
        guard free < minStartBytes else { return nil }
        Log.write("START blocked — only \(free) bytes free")
        return "Not enough disk space (\(freeSpaceDescription(free)) free) — free up room, then record."
    }

    /// "123 MB" below 1GB (where the precision actually matters at these small
    /// thresholds), "4.1 GB" at or above it.
    private static func freeSpaceDescription(_ bytes: Int64) -> String {
        if bytes < 1_000_000_000 {
            return "\(bytes / 1_000_000) MB"
        }
        return String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
    }

    /// Poll free space while recording; auto-finish (saving the take) before the
    /// disk fills up, rather than letting the system kill the stream mid-write.
    private func startDiskMonitor() {
        diskMonitor?.cancel()
        var beats = 0
        diskMonitor = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { return }
                guard phase == .recording, !transitioning else { continue }
                // Flight-recorder heartbeat (~every 30 s): proves bytes are actually
                // flowing to disk mid-recording — the log shows a stalled capture
                // instead of us discovering it after 15 lost minutes.
                beats += 1
                if beats % 10 == 0, let seg = currentSegmentURL {
                    Log.write("HEARTBEAT — segment \(segmentCounter): \(Self.fileSize(seg) / 1_000_000) MB written, disk free \(Self.freeDiskBytes() / 1_000_000_000) GB")
                }
                if availableBytes < Self.lowDiskBytes {
                    Log.write("LOW DISK — auto-finishing to preserve the recording")
                    onPhaseChange?(.recording, "Disk almost full — saving your recording…")
                    // Detach from the shared handle BEFORE finishing: finish()/assemble()
                    // call stopDiskMonitor(), which would otherwise cancel THIS very task
                    // mid-export — a CancellationError that fails the save and (previously)
                    // discarded the clips. Nil-ing it first means stopDiskMonitor() can't
                    // reach this running task.
                    diskMonitor = nil
                    await finish()
                    return
                }
            }
        }
    }

    private func stopDiskMonitor() {
        diskMonitor?.cancel()
        diskMonitor = nil
    }

    // MARK: Merge

    private func merge(_ urls: [URL], to output: URL) async throws {
        let composition = AVMutableComposition()
        let vTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        var audio = RecordingAudio()
        var cursor = CMTime.zero
        for url in urls {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            guard let vTrack, duration.isNumeric, duration > .zero,
                  let video = try await asset.loadTracks(withMediaType: .video).first else {
                throw RecordingError.exportFailed
            }
            let range = CMTimeRange(start: .zero, duration: duration)
            try vTrack.insertTimeRange(range, of: video, at: cursor)
            try await audio.append(asset, range: range, to: composition, at: cursor)
            cursor = CMTimeAdd(cursor, duration)
        }

        // Lossless concat when possible; fall back to a re-encode.
        if let pass = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) {
            do { try await pass.export(to: output, as: .mov); return }
            catch { Log.write("passthrough export failed, re-encoding: \(Self.describe(error))") }
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw RecordingError.exportFailed
        }
        try await export.export(to: output, as: .mov)
    }

    /// Stitch the screen segments into one video, muxing each segment's separate
    /// mic file onto it. Used whenever the mic was captured independently.
    private func composeWithMic(_ screenURLs: [URL], to output: URL) async throws {
        let composition = AVMutableComposition()
        let vTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let aTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var cursor = CMTime.zero
        for screen in screenURLs {
            let sAsset = AVURLAsset(url: screen)
            let dur = try await sAsset.load(.duration)
            if let v = try await sAsset.loadTracks(withMediaType: .video).first {
                try vTrack?.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: v, at: cursor)
            }
            if let micURL = micForSegment[screen] {
                let mAsset = AVURLAsset(url: micURL)
                let mDur = try await mAsset.load(.duration)
                if let a = try await mAsset.loadTracks(withMediaType: .audio).first {
                    let len = CMTimeMinimum(dur, mDur)   // clamp to the screen clip so audio can't drift past video
                    if len > .zero {
                        try? aTrack?.insertTimeRange(CMTimeRange(start: .zero, duration: len), of: a, at: cursor)
                    }
                }
            }
            cursor = CMTimeAdd(cursor, dur)
        }
        if let pass = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) {
            do { try await pass.export(to: output, as: .mov); return }
            catch { Log.write("mic-mux passthrough failed, re-encoding: \(Self.describe(error))") }
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw RecordingError.exportFailed
        }
        try await export.export(to: output, as: .mov)
    }

    private func cleanupSession(preserveRemaining: Bool = false) {
        bubbles.values.forEach { $0.remove() }
        bubbles.removeAll()
        micRecorder.end()
        separateMic = false
        currentMicURL = nil
        micForSegment = [:]
        if let dir = sessionDir {
            if preserveRemaining { _ = rmdir(dir.path) }
            else { try? FileManager.default.removeItem(at: dir) }
        }
        sessionDir = nil
        segments = []
        currentSegmentURL = nil
    }

    // MARK: Delegates

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let desc = Self.describe(error)
        Task { @MainActor in
            // Ignore the stop callback that follows our own stopCapture().
            guard !self.isStopping, self.stream === stream else { return }
            await self.recoverFromUnexpectedStop(reason: desc)
        }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Log.write("recordingOutputDidFinishRecording")
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        let desc = Self.describe(error)
        Task { @MainActor in
            guard !self.isStopping, self.recordingOutput === recordingOutput else { return }
            await self.recoverFromUnexpectedStop(reason: desc)
        }
    }

    /// The system (or a hardware/display change) stopped the stream mid-recording.
    /// Don't throw away the take: finalize and keep what we captured, then try to
    /// resume recording so a meeting keeps going. If we can't resume, save it.
    func recoverFromUnexpectedStop(reason: String) async {
        guard phase == .recording, !transitioning else { return }
        transitioning = true
        defer { transitioning = false }
        self.stream = nil
        self.recordingOutput = nil
        self.endActivity()
        Log.write("STREAM stopped by system (\(reason)) — recovering")

        // Salvage the segment (and its mic file) captured so far.
        await finalizeCurrentSegment()

        // A full disk makes the system kill the stream; resuming would just fail
        // again (and burn space). Save what we have instead of looping.
        if availableBytes < Self.lowDiskBytes {
            Log.write("RECOVER skipped — disk almost full, saving what we have")
            onPhaseChange?(phase, "Disk almost full — saving…")
            await assemble(interrupted: true)
            return
        }

        // Try to keep recording (re-acquire the stream) a few times before giving up.
        if let params, interruptRecoveryCount < 4 {
            interruptRecoveryCount += 1
            onPhaseChange?(phase, "Reconnecting…")
            await startSegment(params)
            if stream != nil || (fileCapture != nil && phase == .recording) {
                Log.write("RECOVER ok — resumed as segment \(segmentCounter)")
                interruptRecoveryCount = 0    // fresh budget for the next interruption
                return                        // recording continues seamlessly
            }
        }
        // Couldn't continue → save whatever we managed to capture.
        await assemble(interrupted: true)
    }

    // MARK: Helpers

    private static func even(_ v: CGFloat) -> Int {
        let n = max(2, Int(v.rounded()))
        return n - (n % 2)
    }

    nonisolated static func describe(_ error: Error) -> String { FriendlyError.describe(error) }

    private static func scaleFactor(for displayID: CGDirectDisplayID) -> CGFloat {
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               number.uint32Value == displayID {
                return screen.backingScaleFactor
            }
        }
        return 2
    }

    /// Durable staging folder INSIDE the library (same volume → instant moves) so
    /// finalized clips survive a crash or an interrupted merge, instead of a temp
    /// dir the OS wipes out. Hidden (leading dot) so the library list skips it.
    private static func makeSessionDir(in folder: URL) -> URL {
        let base = folder
            .appendingPathComponent(".incoming-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                  attributes: [.posixPermissions: 0o700])
        return base
    }

    /// Never replace a previous take, even when several sessions recover in one second.
    nonisolated static func unusedURL(_ proposed: URL) -> URL {
        var candidate = proposed
        var index = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            index += 1
            candidate = proposed.deletingLastPathComponent()
                .appendingPathComponent("\(proposed.deletingPathExtension().lastPathComponent) (\(index))")
                .appendingPathExtension(proposed.pathExtension)
        }
        return candidate
    }

    /// Only successfully moved files leave staging. A missing or unwritable
    /// destination must leave every unsaved clip available for the next launch.
    @discardableResult
    nonisolated static func salvageToLibrary(_ segs: [URL], mic: [URL: URL],
                                             destination: URL = RecordingsLibrary.outputFolder) -> [URL] {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let stamp = fmt.string(from: Date())
        var saved: [URL] = []
        let usable = segs.filter { fileHasData($0) }
        for (i, seg) in usable.enumerated() {
            let suffix = usable.count == 1 ? "" : " — part \(i + 1) of \(usable.count)"
            let dest = unusedURL(destination.appendingPathComponent("Mango Loom \(stamp)\(suffix).mov"))
            do {
                try FileManager.default.moveItem(at: seg, to: dest)
                saved.append(dest)
                if let audio = mic[seg], fileHasData(audio) {
                    let name = dest.deletingPathExtension().lastPathComponent + " (audio).m4a"
                    try FileManager.default.moveItem(at: audio, to: unusedURL(destination.appendingPathComponent(name)))
                }
            } catch {
                Log.write("RECOVERY kept unsaved media in staging — \(describe(error))")
            }
        }
        return saved
    }

    /// Take this snapshot before enabling recording. A later scan could mistake
    /// the first live recording for a crashed session.
    nonisolated static func pendingSessions(in folder: URL = RecordingsLibrary.folder) -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        return (items ?? []).filter { dir in
            guard dir.lastPathComponent.hasPrefix(".incoming-"),
                  let info = try? dir.resourceValues(forKeys: keys) else { return false }
            return info.isDirectory == true && info.isSymbolicLink != true
        }
    }

    @discardableResult
    nonisolated static func recoverOrphans(_ sessions: [URL], destination: URL = RecordingsLibrary.outputFolder) -> Int {
        let fm = FileManager.default
        var remaining = 0
        for dir in sessions {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
                remaining += 1
                continue
            }
            // Never expose uncropped camera intermediates or partial renders as recordings.
            for file in files where file.pathExtension == "mov" {
                let name = file.deletingPathExtension().lastPathComponent
                guard let prefix = [".camera-", ".render-"].first(where: { name.hasPrefix($0) }),
                      UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                try? fm.removeItem(at: file)
            }
            let segs = files.filter { !$0.lastPathComponent.hasPrefix(".") && $0.pathExtension == "mov" && fileHasData($0) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            var mic: [URL: URL] = [:]
            for seg in segs {
                let name = seg.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "segment-", with: "mic-")
                let audio = dir.appendingPathComponent(name + ".m4a")
                if fileHasData(audio) { mic[seg] = audio }
            }
            let saved = salvageToLibrary(segs, mic: mic, destination: destination)
            // The video may have moved successfully before its audio failed.
            for audio in files where audio.pathExtension == "m4a" && fileHasData(audio) && !mic.values.contains(audio) {
                let name = "Mango Loom recovered audio \(UUID().uuidString).m4a"
                try? fm.moveItem(at: audio, to: destination.appendingPathComponent(name))
            }
            Log.write("RECOVER-ON-LAUNCH — rescued \(saved.count) clip(s) from \(dir.lastPathComponent)")
            // rmdir is atomic and fails if even one file remains.
            if rmdir(dir.path) != 0 { remaining += 1 }
        }
        return remaining
    }

    private static func makeOutputURL(in folder: URL) -> URL {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        // Finished recordings go straight to ~/Downloads (user request) — same
        // volume as the staging folder, so this stays an instant move.
        return folder.appendingPathComponent("Mango Loom \(fmt.string(from: Date())).mov")
    }
}

// MARK: - SCStreamOutput (drains the pipeline so it never stalls)

extension RecordingController: SCStreamOutput {
    nonisolated func stream(_ stream: SCStream,
                            didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        switch type {
        case .screen:
            if !sawScreenFrame, CMSampleBufferGetImageBuffer(sampleBuffer) != nil {
                sawScreenFrame = true
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
                Task { @MainActor in
                    guard self.timingStream === stream, let take = self.currentBubble,
                          abs(pts - take.screenStart) < 10 else { return }
                    take.screenStart = pts
                }
                Log.write("first SCREEN frame")
            }
        case .microphone:
            handleMicBuffer(sampleBuffer)
        default:
            break
        }
    }

    /// Track how long the mic has been below the silence threshold; flip the
    /// warning after a short grace period so brief pauses don't trigger it.
    nonisolated private func handleMicBuffer(_ sampleBuffer: CMSampleBuffer) {
        let level = Self.rmsDB(sampleBuffer)               // dBFS (≈ -160 silent … 0 max)
        var dur = CMSampleBufferGetDuration(sampleBuffer).seconds
        if !dur.isFinite || dur <= 0 { dur = 0.02 }
        if level < -50 { micQuietAccum += dur } else { micQuietAccum = 0 }
        let silent = micQuietAccum > 1.2
        if silent != micSilent {
            micSilent = silent
            Task { @MainActor in self.onMicSilent?(silent) }
        }
    }

    /// RMS loudness of an audio sample buffer in dBFS (handles Float32 / Int16).
    nonisolated static func rmsDB(_ sampleBuffer: CMSampleBuffer) -> Float {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee else { return -160 }
        var blockBuffer: CMBlockBuffer?
        var abl = AudioBufferList()
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: &abl,
            bufferListSize: MemoryLayout<AudioBufferList>.size, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &blockBuffer)
        guard status == noErr else { return -160 }
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bits = asbd.mBitsPerChannel
        var sum: Double = 0
        var count = 0
        for buffer in UnsafeMutableAudioBufferListPointer(&abl) {
            guard let data = buffer.mData else { continue }
            let bytes = Int(buffer.mDataByteSize)
            if isFloat, bits == 32 {
                let n = bytes / MemoryLayout<Float32>.size
                let p = data.bindMemory(to: Float32.self, capacity: n)
                for i in 0 ..< n { let s = Double(p[i]); sum += s * s }
                count += n
            } else if bits == 16 {
                let n = bytes / MemoryLayout<Int16>.size
                let p = data.bindMemory(to: Int16.self, capacity: n)
                for i in 0 ..< n { let s = Double(p[i]) / 32768.0; sum += s * s }
                count += n
            }
        }
        guard count > 0 else { return -160 }
        let rms = (sum / Double(count)).squareRoot()
        return rms > 0 ? Float(20 * log10(rms)) : -160
    }
}
