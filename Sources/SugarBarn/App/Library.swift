import AppKit
import FileCore
import Observation

extension Notification.Name {
    static let sugarBarnFileSortChanged = Notification.Name("SugarBarnFileSortChanged")
}

enum Startup: String, CaseIterable, Codable, Identifiable {
    case home = "主页", folder = "指定目录", workspace = "上次工作区"
    var id: Self { self }
    static let available: [Self] = [.folder, .workspace]
}

enum PreferencesSection { case general, display, shortcuts, remote, proxy }

enum NewTabLocation: String, CaseIterable, Identifiable, Codable {
    case previousTab = "与左侧标签相同", folder = "指定目录"
    var id: Self { self }
}

enum SidebarSection: String, CaseIterable, Codable {
    case home, quickAccess, finderFavorites, smartFolders, libraries, remote, directoryTree, network, cloud, locations

    static let defaultOrder: [Self] = [
        .quickAccess, .finderFavorites, .smartFolders, .libraries, .remote, .directoryTree, .cloud, .locations, .network
    ]

    var title: String {
        switch self {
        case .home: "主页"
        case .quickAccess: "快速访问"
        case .finderFavorites: "访达收藏"
        case .smartFolders: "搜索结果集"
        case .libraries: "项目资料库"
        case .remote: "远程位置"
        case .directoryTree: "目录树"
        case .network: "网络卷"
        case .cloud: "云目录"
        case .locations: "位置"
        }
    }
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

enum TabCacheLifetime: Int, Codable, CaseIterable, Identifiable {
    case oneMinute = 1, fiveMinutes = 5, fifteenMinutes = 15, thirtyMinutes = 30, never = 0

    var id: Self { self }
    var title: String { self == .never ? "始终保留" : "\(rawValue) 分钟" }
    var duration: Duration? { self == .never ? nil : .seconds(rawValue * 60) }
}

struct Preferences: Codable {
    static let tabBarRowOptions = 1...3

    enum CodingKeys: String, CodingKey, CaseIterable {
        case startup, startupFolder, newTabLocation, newTabFolder, tabCacheLifetime, tabBarRows, collapsesSearchField
        case recordsClipboardHistory, showsRecentFoldersDuringDrag, quickAccessOrder, hiddenQuickAccess
        case shortcuts, keys, terminalShortcut, actionSearchShortcut, externalDiffTool, hidden, extensions, checkboxes
        case workspaceStyle, tabBarUnderline, appIcon, theme, fileIconTheme, detailColumns, cachesFolderSizes, hiddenSidebarSections, sidebarSectionOrder
        case sidebarItemIcons, showsDualBrowseRoot, fileSort, fileSortAscending, fileSortColumn
    }

    var startup: Startup = .folder
    var startupFolder: LocationReference?
    var newTabLocation: NewTabLocation?
    var newTabFolder: LocationReference?
    var tabCacheLifetime: TabCacheLifetime?
    var tabBarRows: Int?
    var collapsesSearchField: Bool?
    var recordsClipboardHistory: Bool?
    var showsRecentFoldersDuringDrag: Bool?
    var showsDualBrowseRoot: Bool?
    var quickAccessOrder: [String]?
    var hiddenQuickAccess: Set<String>?
    var shortcuts: [String: ShortcutBinding]?
    var keys: KeyPreset = .mac
    var terminalShortcut: TerminalShortcut = .grave
    var actionSearchShortcut: ActionSearchShortcut?
    var externalDiffTool: URL?
    var hidden = false
    var extensions = true
    var checkboxes = false
    var workspaceStyle: WorkspaceStyle?
    var tabBarUnderline: TabBarUnderline?
    var appIcon: AppIcon?
    var theme: AppTheme?
    var fileIconTheme: FileIconTheme? = .vscodeIcons
    var detailColumns: Set<DetailColumn>?
    var fileSort: DirectorySort?
    var fileSortAscending: Bool?
    var fileSortColumn: DetailColumn?
    var cachesFolderSizes: Bool?
    var hiddenSidebarSections: Set<SidebarSection>?
    var sidebarSectionOrder: [SidebarSection]?
    var sidebarItemIcons: [String: [String: String]]?

    var orderedSidebarSections: [SidebarSection] {
        var seen = Set<SidebarSection>()
        return ((sidebarSectionOrder ?? []) + SidebarSection.defaultOrder)
            .filter { $0 != .home && seen.insert($0).inserted }
    }

    var selectedWorkspaceStyle: WorkspaceStyle { workspaceStyle ?? .macOS }
    var selectedTabBarUnderline: TabBarUnderline { tabBarUnderline ?? .none }
    var selectedAppIcon: AppIcon { appIcon ?? .sugarBarn }
    var selectedTheme: AppTheme { theme ?? .standard }
    var selectedFileIconTheme: FileIconTheme { fileIconTheme ?? .vscodeIcons }
    var maximumTabBarRows: Int {
        let options = Self.tabBarRowOptions
        return min(options.upperBound, max(options.lowerBound, tabBarRows ?? options.lowerBound))
    }
    var searchFieldCollapses: Bool { collapsesSearchField ?? true }
    var clipboardHistoryEnabled: Bool { recordsClipboardHistory ?? true }
    var recentFolderDropEnabled: Bool { showsRecentFoldersDuringDrag ?? true }
    var recentAccessEnabled: Bool {
        showsSidebar(.quickAccess) && hiddenQuickAccess?.contains("recentFiles") != true
    }

    func showsSidebar(_ section: SidebarSection) -> Bool { hiddenSidebarSections?.contains(section) != true }
}

struct WorkspaceSnapshot: Codable {
    var tabs: [TabSnapshot]
    var active: Int
    var namedID: UUID?
    var moduleLayout: WorkspaceModuleLayout? = nil
}

struct TabSnapshot: Codable {
    var left: LocationReference?
    var right: LocationReference?
    var split: Bool
    var onRight: Bool
    var leftView: PaneViewSnapshot?
    var rightView: PaneViewSnapshot?
    var leftLibrary: UUID?
    var rightLibrary: UUID?
    var leftRemote: RemoteLocation? = nil
    var rightRemote: RemoteLocation? = nil
    var leftRecentFiles: Bool? = nil
    var rightRecentFiles: Bool? = nil
    var leftBrowseRoot: LocationReference? = nil
    var rightBrowseRoot: LocationReference? = nil
}

struct PaneViewSnapshot: Codable {
    var mode: PaneViewMode
    var sort: DirectorySort
    var ascending: Bool
    var grouping: FileGrouping
    var visibleColumns: Set<DetailColumn>
    var widths: [DetailColumn: CGFloat]
    var usesDefaultColumns: Bool? = nil
    var sortsByRecentAccess: Bool? = nil
    var sortColumn: DetailColumn? = nil
    var directoryTreeOrder: DirectoryTreeOrder? = nil
    var listLayout: FileListLayout? = nil
    var thumbnailScale: ThumbnailScale? = nil
}

struct NamedWorkspace: Identifiable, Codable {
    let id: UUID
    var name: String
    var snapshot: WorkspaceSnapshot
    var menuOverrides: [MenuObject: [MenuPlacement]]?
    var toolbarOverride: ToolbarLayout?
}

struct SmartFolder: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var root: LocationReference
    var criteria: AdvancedSearch
}

@MainActor
@Observable
final class Library {
    static let shared = Library()
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var finishedLoading = false

    var settings = Preferences() {
        didSet {
            save(settings, "settings")
            guard finishedLoading else { return }
            if settings.fileSort != oldValue.fileSort || settings.fileSortAscending != oldValue.fileSortAscending
                || settings.fileSortColumn != oldValue.fileSortColumn {
                NotificationCenter.default.post(name: .sugarBarnFileSortChanged, object: nil)
            }
            if settings.shortcut(for: "clipboardHistory") != oldValue.shortcut(for: "clipboardHistory") {
                ClipboardHotKey.shared.update(settings.shortcut(for: "clipboardHistory"))
            }
            if settings.selectedAppIcon != oldValue.selectedAppIcon {
                settings.selectedAppIcon.apply()
            }
            if settings.selectedTheme != oldValue.selectedTheme {
                settings.selectedTheme.applyAppearance()
            }
            if settings.clipboardHistoryEnabled != oldValue.clipboardHistoryEnabled {
                FileClipboard.shared.monitorForeground(NSApp.isActive)
            }
            if oldValue.cachesFolderSizes == true, settings.cachesFolderSizes != true {
                FolderSizeCache.shared.removeAll()
            }
        }
    }
    var pins: [LocationReference] = [] { didSet { save(pins, "pins") } }
    var favorites: [LocationReference] = [] { didSet { save(favorites, "favorites") } }
    var recent: [LocationReference] = [] { didSet { save(recent, "recent") } }
    var recentFolders: [LocationReference] = [] { didSet { save(recentFolders, "recentFolders") } }
    var knownVolumes: [LocationReference] = [] { didSet { save(knownVolumes, "volumes") } }
    var networkVolumes: [LocationReference] = [] { didSet { save(networkVolumes, "networkVolumes") } }
    var interruptedNetworkMounts: Set<String> = []
    var resourceLibraries: [ResourceLibrary] = [] { didSet { save(resourceLibraries, "resourceLibraries") } }
    var cloudLocations: [LocationReference] = []
    var smartFolders: [SmartFolder] = [] { didSet { save(smartFolders, "smartFolders") } }
    var workspace: WorkspaceSnapshot? { didSet { save(workspace, "workspace") } }
    var toolbarLayout: ToolbarLayout? { didSet { save(toolbarLayout, "toolbarLayout") } }
    var menuLayouts: [MenuObject: [MenuPlacement]] = [:] { didSet { save(menuLayouts, "contextMenuLayouts") } }
    var archivePresets: [ArchivePreset] = [] { didSet { save(archivePresets, "archivePresets") } }
    var sshConnections: [SSHConnection] = [] {
        didSet {
            save(sshConnections, "sshConnections")
            RemoteSessions.shared.connectionsChanged(from: oldValue, to: sshConnections)
        }
    }
    var remoteActions: [RemoteAction] = [] { didSet { save(remoteActions, "remoteActions") } }
    var remoteMappings: [RemoteMapping] = [] {
        didSet {
            save(remoteMappings, "remoteMappings")
            RemoteSessions.shared.mappingsChanged(from: oldValue, to: remoteMappings)
            let removed = Set(oldValue.map(\.id)).subtracting(remoteMappings.map(\.id))
            if !removed.isEmpty { RemoteMounts.shared.forgetMounts(removed) }
        }
    }
    var preferencesSection = PreferencesSection.general
    var importedProxyRevision = 0
    var importedLoginItemRevision = 0
    var importedRemoteRevision = 0
    var editingRemoteMaps = false
    var selectedRemoteMapID: UUID?
    var selectedSSHConnectionID: UUID?
    let remoteSetup = RemoteSetup()
    var namedWorkspaces: [NamedWorkspace] = [] { didSet { save(namedWorkspaces, "namedWorkspaces") } }
    var volumeRevision = 0
    @ObservationIgnored private var volumeObservers: [NSObjectProtocol] = []

    private init() {
        SugarBarnStorage.migratePreferences()
        if var saved: Preferences = load("settings") {
            if saved.fileIconTheme == nil { saved.fileIconTheme = .system }
            if saved.startup == .home { saved.startup = .folder }
            saved.shortcuts?.removeValue(forKey: "home")
            saved.hiddenSidebarSections?.remove(.home)
            settings = saved
        }
        pins = load("pins") ?? []
        favorites = load("favorites") ?? []
        recent = load("recent") ?? []
        recentFolders = load("recentFolders") ?? []
        knownVolumes = load("volumes") ?? []
        networkVolumes = load("networkVolumes") ?? []
        resourceLibraries = load("resourceLibraries") ?? []
        smartFolders = load("smartFolders") ?? []
        workspace = load("workspace")
        namedWorkspaces = load("namedWorkspaces") ?? []
        archivePresets = load("archivePresets") ?? []
        sshConnections = load("sshConnections") ?? []
        remoteActions = load("remoteActions") ?? []
        remoteMappings = load("remoteMappings") ?? []
        menuLayouts = load("contextMenuLayouts") ?? [:]
        toolbarLayout = load("toolbarLayout")
        refreshVolumes()
        let center = NSWorkspace.shared.notificationCenter
        volumeObservers = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                           NSWorkspace.didRenameVolumeNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] event in
                let path = (event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
                Task { @MainActor in
                    if let path, name != NSWorkspace.didRenameVolumeNotification {
                        self?.interruptedNetworkMounts.remove(path)
                    }
                    self?.refreshVolumes()
                }
            }
        }
        finishedLoading = true
    }

    var standardDirectories: [(String, URL, String)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [("个人目录", home, "house"), ("桌面", home.appendingPathComponent("Desktop"), "desktopcomputer"),
                ("下载", home.appendingPathComponent("Downloads"), "arrow.down.circle"),
                ("文稿", home.appendingPathComponent("Documents"), "doc")]
    }

    func pin(_ url: URL) {
        addQuickAccessFolder(url)
    }

    func saveSmartFolder(_ folder: SmartFolder, replacing original: SmartFolder?) throws {
        if let original {
            guard let index = smartFolders.firstIndex(where: { $0.id == original.id }) else {
                throw FileProblem("搜索结果集已在另一窗口移除。")
            }
            guard smartFolders[index] == original else {
                throw FileProblem("搜索结果集已在另一窗口更新，请重新打开编辑。")
            }
            smartFolders[index] = folder
        } else {
            smartFolders.append(folder)
        }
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

    func recordFolderVisit(_ folder: LocationReference) {
        guard settings.recentAccessEnabled, recentFolders.first != folder else { return }
        recentFolders = [folder] + recentFolders.filter { $0.id != folder.id }.prefix(39)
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
        var network = networkVolumes
        let mounted = SMBMount.mounted()
        interruptedNetworkMounts.formIntersection(Set(mounted.map { $0.root.path }))
        for mount in mounted {
            let entry = LocationReference(mount.root)
            if let index = network.firstIndex(where: { $0.id == entry.id }) {
                network[index] = entry
            } else {
                network.append(entry)
            }
        }
        if network != networkVolumes { networkVolumes = network }
        cloudLocations = CloudLocations.enabled().map { LocationReference($0) }
        volumeRevision += 1
    }

    private func load<T: Decodable>(_ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
}
