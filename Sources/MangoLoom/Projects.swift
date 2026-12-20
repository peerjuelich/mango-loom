import Foundation
import AppKit

/// An editable project: a clean screen recording + a separate camera recording
/// + the keyframes that position the camera circle over time. Saved on disk so
/// it can be re-opened in the editor later.
struct EditProjectData: Codable {
    var keyframes: [Keyframe]
    var duration: Double
}

struct ProjectRef: Identifiable, Hashable {
    let folder: URL
    let date: Date
    var id: URL { folder }
    var screenURL: URL { folder.appendingPathComponent("screen.mov") }
    var cameraURL: URL { folder.appendingPathComponent("camera.mov") }
    var jsonURL: URL { folder.appendingPathComponent("project.json") }
    var name: String { folder.lastPathComponent }
}

enum Projects {
    static var folder: URL {
        let dir = RecordingsLibrary.folder.appendingPathComponent("Projects", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Move the recorded screen + camera into a new project folder and save data.
    static func create(screen: URL, camera: URL, duration: Double,
                       keyframes: [Keyframe], name: String) -> ProjectRef? {
        let dir = folder.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dstScreen = dir.appendingPathComponent("screen.mov")
        let dstCamera = dir.appendingPathComponent("camera.mov")
        do {
            try? FileManager.default.removeItem(at: dstScreen)
            try? FileManager.default.removeItem(at: dstCamera)
            try FileManager.default.moveItem(at: screen, to: dstScreen)
            try FileManager.default.copyItem(at: camera, to: dstCamera)
        } catch {
            Log.write("project create failed: \(error.localizedDescription)")
            return nil
        }
        let ref = ProjectRef(folder: dir, date: Date())
        save(ref, data: EditProjectData(keyframes: keyframes, duration: duration))
        return ref
    }

    static func save(_ ref: ProjectRef, data: EditProjectData) {
        if let json = try? JSONEncoder().encode(data) {
            try? json.write(to: ref.jsonURL)
        }
    }

    static func load(_ ref: ProjectRef) -> EditProjectData {
        if let data = try? Data(contentsOf: ref.jsonURL),
           let proj = try? JSONDecoder().decode(EditProjectData.self, from: data) {
            return proj
        }
        return EditProjectData(keyframes: [Keyframe(t: 0, layout: .defaultBottomRight)], duration: 0)
    }

    static func all() -> [ProjectRef] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles])) ?? []
        return items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("project.json").path) }
            .map { dir in
                let d = (try? dir.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                return ProjectRef(folder: dir, date: d)
            }
            .sorted { $0.date > $1.date }
    }

    static func delete(_ ref: ProjectRef) {
        try? FileManager.default.trashItem(at: ref.folder, resultingItemURL: nil)
    }
}
