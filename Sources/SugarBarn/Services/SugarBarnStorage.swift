import Foundation

enum SugarBarnStorage {
    private static let bundleIdentifier = "app.tangorai.sugarbarn"
    private static let previousBundleIdentifier = "io.github.llmstudy.macosplorer"

    static func migratePreferences() {
        guard Bundle.main.bundleIdentifier == bundleIdentifier else { return }
        migratePreferences(in: .standard, from: previousBundleIdentifier, to: bundleIdentifier)
    }

    static func migratePreferences(in defaults: UserDefaults, from previousDomain: String, to currentDomain: String) {
        let migratedKey = "didMigrateBundlePreferences"
        var current = defaults.persistentDomain(forName: currentDomain) ?? [:]
        guard current[migratedKey] as? Bool != true else { return }
        let previous = defaults.persistentDomain(forName: previousDomain) ?? [:]
        current.merge(previous) { saved, _ in saved }
        current[migratedKey] = true
        defaults.setPersistentDomain(current, forName: currentDomain)
    }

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
