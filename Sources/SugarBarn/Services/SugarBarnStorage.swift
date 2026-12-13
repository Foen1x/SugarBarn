import Foundation

enum SugarBarnStorage {
    static func url(for name: String, directoryHint: URL.DirectoryHint = .inferFromPath) -> URL {
        let support = URL.applicationSupportDirectory
        let current = support.appending(path: "SugarBarn", directoryHint: .isDirectory)
            .appending(path: name, directoryHint: directoryHint)
        let previous = support.appending(path: "Macosplorer", directoryHint: .isDirectory)
            .appending(path: name, directoryHint: directoryHint)
        // Keep existing mounts, bookmarks, and resumable transfers at their recorded paths.
        if !FileManager.default.fileExists(atPath: current.path), FileManager.default.fileExists(atPath: previous.path) {
            return previous
        }
        return current
    }
}
