import AVFoundation
import CoreAudio

/// Enumerates available cameras and microphones.
enum Devices {
    static func cameras() -> [CaptureDeviceInfo] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        // Continuity / Desk View cameras (iPhone as webcam) when present.
        types.append(.continuityCamera)
        types.append(.deskViewCamera)
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: .unspecified
        )
        return session.devices.map { CaptureDeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    static func mics() -> [CaptureDeviceInfo] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        return session.devices.map {
            CaptureDeviceInfo(id: $0.uniqueID, name: $0.localizedName, isWiredUSB: isWiredUSB($0.uniqueID))
        }
    }

    /// The mic Mango Loom should switch to automatically, if any — a DJI Mic
    /// Mini takes priority when several wired mics are connected at once.
    /// Built-in and Bluetooth/wireless mics are never auto-selected; picking
    /// those is left to the user via the mic list.
    static func preferredMic(from mics: [CaptureDeviceInfo]) -> CaptureDeviceInfo? {
        let wired = mics.filter(\.isWiredUSB)
        return wired.first { $0.name.localizedCaseInsensitiveContains("DJI") } ?? wired.first
    }

    // MARK: - Wired (USB) vs. wireless (Bluetooth) detection

    /// True if `uniqueID` (an `AVCaptureDevice.uniqueID`, which for audio
    /// devices is the Core Audio device UID) is connected over wired USB —
    /// i.e. plugged into a USB-C port — as opposed to Bluetooth/wireless or
    /// the built-in mic.
    private static func isWiredUSB(_ uniqueID: String) -> Bool {
        guard let deviceID = audioDeviceID(forUID: uniqueID) else { return false }
        var transportType: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transportType)
        return status == noErr && transportType == kAudioDeviceTransportTypeUSB
    }

    private static func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        let cfUID = uid as CFString
        var propSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let qualifierSize = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafePointer(to: cfUID) { uidPtr in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       qualifierSize, uidPtr, &propSize, &deviceID)
        }
        return status == noErr && deviceID != kAudioObjectUnknown ? deviceID : nil
    }
}
