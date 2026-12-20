import Foundation

/// Turns a raw system error into something a user can actually act on. The
/// one case worth special-casing everywhere: a full disk surfaces as cryptic
/// codes ("NSPOSIXErrorDomain error 28", "NSCocoaErrorDomain 640") that don't
/// tell anyone to go delete files.
enum FriendlyError {
    static func describe(_ error: Error) -> String {
        if isDiskFull(error) {
            return "Your disk is full — free up some space (Downloads, Trash, old recordings), then try again."
        }
        // A custom LocalizedError already has a good, hand-written message —
        // use it as-is instead of wrapping it in a raw domain/code dump.
        if let described = (error as? LocalizedError)?.errorDescription {
            return described
        }
        let e = error as NSError
        Log.write("ERROR domain=\(e.domain) code=\(e.code) desc=\(e.localizedDescription) userInfo=\(e.userInfo)")
        return "[\(e.domain.replacingOccurrences(of: "com.apple.", with: "")) \(e.code)] \(e.localizedDescription)"
    }

    /// True for any flavor of "the disk is full" macOS throws at us: a raw
    /// POSIX ENOSPC, or Foundation's own out-of-space Cocoa error code. Some
    /// frameworks (AVFoundation, CoreMedia) wrap the real cause as an
    /// underlying error, so check that chain too.
    static func isDiskFull(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSPOSIXErrorDomain, e.code == Int(ENOSPC) { return true }
        if e.domain == NSCocoaErrorDomain, e.code == NSFileWriteOutOfSpaceError { return true }
        if let underlying = e.userInfo[NSUnderlyingErrorKey] as? Error { return isDiskFull(underlying) }
        return false
    }
}
