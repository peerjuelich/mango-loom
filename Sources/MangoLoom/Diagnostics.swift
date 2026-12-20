import AppKit
import AVFoundation
import CoreWLAN

/// A one-line snapshot of everything about the machine's state that tends to
/// explain "it didn't work" reports that a bare status message can't:
/// free disk, camera/mic device + permission, Wi-Fi/Bluetooth power, screen
/// layout, and what app + fullscreen/Space state was in front. Logged at the
/// moments recording conditions actually matter (arming, hitting record,
/// opening the area selector) so a "Send log" export carries the full picture
/// without needing a live repro.
enum Diagnostics {
    static func snapshot(_ context: String) {
        var parts: [String] = []

        let freeGB = Double(RecordingController.freeDiskBytes()) / 1_000_000_000
        parts.append(String(format: "disk=%.1fGB", freeGB))

        let screens = NSScreen.screens.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" }
        parts.append("screens=[\(screens.joined(separator: ","))]")

        if let front = NSWorkspace.shared.frontmostApplication {
            parts.append("frontApp=\(front.localizedName ?? front.bundleIdentifier ?? "?")")
        } else {
            parts.append("frontApp=none")
        }
        // Heuristic: a fullscreen app's Space hides the menu bar and Dock, so the
        // active screen's visible area matches its full frame exactly.
        if let main = NSScreen.main {
            let likelyFullScreenSpace = main.visibleFrame.height == main.frame.height
            parts.append("fullScreenSpace=\(likelyFullScreenSpace)")
        }

        parts.append("cameraAuth=\(authName(AVCaptureDevice.authorizationStatus(for: .video)))")
        parts.append("camerasSeen=\(Devices.cameras().count)")
        parts.append("micAuth=\(authName(AVCaptureDevice.authorizationStatus(for: .audio)))")

        if let wifi = CWWiFiClient.shared().interface() {
            parts.append("wifi=\(wifi.powerOn() ? "on" : "off")")
        } else {
            parts.append("wifi=unavailable")
        }
        // Deliberately no Bluetooth check here: IOBluetoothHostController requires
        // an NSBluetoothAlwaysUsageDescription in Info.plist, or the OS hard-kills
        // the process the instant it's touched (no exception to catch — this is
        // exactly what happened when this was tried: recording appeared to make
        // the whole app "close"). Not worth the extra permission prompt for a
        // diagnostics line.

        Log.write("DIAGNOSTIC [\(context)] — \(parts.joined(separator: " · "))")
    }

    private static func authName(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }
}
