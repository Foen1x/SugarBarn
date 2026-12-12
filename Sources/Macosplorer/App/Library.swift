import AppKit
import FileCore
import Observation

enum Startup: String, CaseIterable, Codable, Identifiable {
    case home = "主页", folder = "指定目录", workspace = "上次工作区"
    var id: Self { self }
}

enum KeyPreset: String, CaseIterable, Codable, Identifiable {
    case mac = "Mac", windows = "Windows"
    var id: Self { self }

    var openHint: String { self == .mac ? "⌘↓" : "↩" }
    var renameHint: String { self == .mac ? "↩" : "F2" }
    var copyHint: String { self == .mac ? "⌘C" : "⌃C" }
    var cutHint: String { self == .mac ? "⌘X" : "⌃X" }
    var pasteHint: String { self == .mac ? "⌘V" : "⌃V" }
    var addressHint: String { self == .mac ? "⌘L" : "⌃L" }
}

enum TerminalShortcut: String, CaseIterable, Codable, Identifiable {
    case grave = "⌃反引号", t = "⌃⌥T", j = "⌘⇧J"
    var id: Self { self }

    var key: String {
        switch self {
        case .grave: String(UnicodeScalar(96)!)
        case .t: "t"
        case .j: "j"
        }
    }

    var modifiers: NSEvent.ModifierFlags {
        switch self {
        case .grave: .control
        case .t: [.control, .option]
        case .j: [.command, .shift]
        }
    }
}

struct Preferences: Codable {
    var startup: Startup = .folder
    var startupFolder: LocationReference?
    var keys: KeyPreset = .mac
    var terminalShortcut: TerminalShortcut = .grave
    var hidden = false
    var extensions = true
    var checkboxes = false
}

struct WorkspaceSnapshot: Codable {
    var tabs: [TabSnapshot]
    var active: Int
}

struct TabSnapshot: Codable {
    var left: LocationReference?
    var right: LocationReference?
    var split: Bool
    var onRight: Bool
}

@MainActor
@Observable
final class Library {
    static let shared = Library()
    @ObservationIgnored private let defaults = UserDefaults.standard

    var settings = Preferences() { didSet { save(settings, "settings") } }
    var pins: [LocationReference] = [] { didSet { save(pins, "pins") } }
    var favorites: [LocationReference] = [] { didSet { save(favorites, "favorites") } }
    var recent: [LocationReference] = [] { didSet { save(recent, "recent") } }
    var knownVolumes: [LocationReference] = [] { didSet { save(knownVolumes, "volumes") } }
    var workspace: WorkspaceSnapshot? { didSet { save(workspace, "workspace") } }
    var volumeRevision = 0
    @ObservationIgnored private var volumeObservers: [NSObjectProtocol] = []

    private init() {
        settings = load("settings") ?? Preferences()
        pins = load("pins") ?? []
        favorites = load("favorites") ?? []
        recent = load("recent") ?? []
        knownVolumes = load("volumes") ?? []
        workspace = load("workspace")
        refreshVolumes()
        let center = NSWorkspace.shared.notificationCenter
        volumeObservers = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                           NSWorkspace.didRenameVolumeNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshVolumes() }
            }
        }
    }

    var standardDirectories: [(String, URL, String)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [("个人目录", home, "house"), ("桌面", home.appendingPathComponent("Desktop"), "desktopcomputer"),
                ("下载", home.appendingPathComponent("Downloads"), "arrow.down.circle"),
                ("文稿", home.appendingPathComponent("Documents"), "doc")]
    }

    func pin(_ url: URL) {
        guard !pins.contains(where: { $0.url.path == url.path }) else { return }
        pins.append(LocationReference(url))
    }

    func favorite(_ url: URL) {
        guard !favorites.contains(where: { $0.url.path == url.path }) else { return }
        favorites.append(LocationReference(url))
    }

    func recordOpened(_ url: URL) {
        recent.removeAll { $0.url.path == url.path }
        recent.insert(LocationReference(url), at: 0)
        if recent.count > 100 { recent.removeLast(recent.count - 100) }
    }

    func refreshVolumes() {
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeNameKey, .volumeIsBrowsableKey, .volumeIsLocalKey],
            options: [.skipHiddenVolumes]
        ) ?? []
        var next = knownVolumes
        for url in volumes where url.path == "/" || url.deletingLastPathComponent().path == "/Volumes" {
            guard let info = try? url.resourceValues(forKeys: [.volumeIsBrowsableKey, .volumeIsLocalKey]),
                  info.volumeIsBrowsable != false, info.volumeIsLocal != false else { continue }
            let entry = LocationReference(url)
            if let index = next.firstIndex(where: {
                if let uuid = entry.volume?.uuid { return $0.volume?.uuid == uuid }
                return $0.url.path == url.path
            }) { next[index] = entry } else { next.append(entry) }
        }
        if next != knownVolumes { knownVolumes = next }
        volumeRevision += 1
    }

    private func load<T: Decodable>(_ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
}
