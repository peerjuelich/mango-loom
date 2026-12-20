import XCTest
@testable import MangoLoom

final class RecordingRecoveryTests: XCTestCase {
    private let fm = FileManager.default

    private func stagedClip(in root: URL, name: String = "test") throws -> URL {
        let dir = root.appendingPathComponent(".incoming-\(name)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let clip = dir.appendingPathComponent("segment-1.mov")
        try Data(repeating: 42, count: 32768).write(to: clip)
        return clip
    }

    func testMissingDestinationPreservesClipAndMicUntilRetry() throws {
        let root = makeTempDir()
        let clip = try stagedClip(in: root)
        let mic = clip.deletingLastPathComponent().appendingPathComponent("mic-1.m4a")
        try Data(repeating: 7, count: 2048).write(to: mic)
        let downloads = root.appendingPathComponent("Downloads")
        let pending = RecordingController.pendingSessions(in: root)
        XCTAssertEqual(RecordingController.recoverOrphans(pending, destination: downloads), 1)
        XCTAssertEqual(try Data(contentsOf: clip), Data(repeating: 42, count: 32768))
        XCTAssertEqual(try Data(contentsOf: mic), Data(repeating: 7, count: 2048))

        try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
        XCTAssertEqual(RecordingController.recoverOrphans(pending, destination: downloads), 0)
        XCTAssertTrue(RecordingController.pendingSessions(in: root).isEmpty)
        let files = try fm.contentsOfDirectory(at: downloads, includingPropertiesForKeys: nil)
        XCTAssertEqual(Set(files.map(\.pathExtension)), ["mov", "m4a"])
    }

    func testRecoveryOnlyTouchesStartupSnapshotAndLeavesUnknownFiles() throws {
        let root = makeTempDir()
        let clip = try stagedClip(in: root)
        let pending = RecordingController.pendingSessions(in: root)
        let live = try stagedClip(in: root, name: "active")
        let leftover = clip.deletingLastPathComponent().appendingPathComponent("partial.mov")
        try Data([1, 2]).write(to: leftover)
        XCTAssertEqual(RecordingController.recoverOrphans(pending, destination: root), 1)
        XCTAssertFalse(fm.fileExists(atPath: clip.path))
        XCTAssertTrue(fm.fileExists(atPath: live.path))
        XCTAssertTrue(fm.fileExists(atPath: leftover.path))
    }

    func testExistingTakesAreNeverOverwritten() throws {
        let root = makeTempDir()
        let target = root.appendingPathComponent("Mango Loom.mov")
        try Data([1]).write(to: target)
        let next = RecordingController.unusedURL(target)
        XCTAssertEqual(next.lastPathComponent, "Mango Loom (2).mov")
        try Data([2]).write(to: next)
        XCTAssertEqual(RecordingController.unusedURL(target).lastPathComponent, "Mango Loom (3).mov")
        XCTAssertEqual(try Data(contentsOf: target), Data([1]))
    }
}
