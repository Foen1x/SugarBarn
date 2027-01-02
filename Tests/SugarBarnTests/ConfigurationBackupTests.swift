import FileCore
import Foundation
import XCTest
@testable import SugarBarn

final class ConfigurationBackupTests: XCTestCase {
    private let header = "format = \"sugarbarn-config\"\nschema_version = 1\n"

    @MainActor
    func testDraftInheritanceIndependentDefaultsAndOptimisticBatch() throws {
        let library = Library.shared
        let saved = (library.namedWorkspaces, library.menuLayouts, library.toolbarLayout)
        defer { (library.namedWorkspaces, library.menuLayouts, library.toolbarLayout) = saved }
        let one = UUID(), two = UUID()
        let original = [MenuPlacement(id: "open", section: .more)]
        library.menuLayouts = [.file: original]
        library.namedWorkspaces = [one, two].map { id in
            NamedWorkspace(id: id, name: id.uuidString, snapshot: .init(tabs: [
                .init(left: nil, right: nil, split: false, onRight: false)
            ], active: 0, namedID: id), menuOverrides: [.file: original])
        }
        let file = LayoutDraft.Target(workspace: true, object: .file)
        let folder = LayoutDraft.Target(workspace: false, object: .directory)
        let local = LayoutDraft.Target(workspace: true, object: nil)
        let first = LayoutDraft(workspaceID: one)
        first.visit(file)
        first.followGlobal(file)
        XCTAssertEqual(first.changes, [file])
        try first.commit()
        let second = LayoutDraft(workspaceID: two)
        second.visit(file)
        second.reset(file)
        try second.commit()

        first.visit(folder)
        first.edit(file.global, from: .menu(original), to: .menu(MenuObject.file.defaults))
        first.edit(folder, from: .menu(MenuObject.directory.defaults), to: .menu(original))
        XCTAssertEqual(first.menu(file), MenuObject.file.defaults)
        XCTAssertEqual(first.menu(folder), original)
        XCTAssertEqual(library.menuLayouts, [.file: original])
        library.menuLayouts[.directory] = []
        XCTAssertThrowsError(try first.commit())
        XCTAssertEqual(library.menuLayouts[.file], original)
        first.reload(folder)
        try first.commit()
        let export = ConfigurationBackup(namedWorkspaces: library.namedWorkspaces, menus: library.menuLayouts)
        let restored = try ConfigurationBackup.decode(export.encoded(), over: .init()).configuration
        XCTAssertNil(restored.namedWorkspaces[0].menuOverrides?[.file])
        XCTAssertEqual(restored.namedWorkspaces[1].menuOverrides?[.file], [])
        XCTAssertEqual(restored.menus[.file], MenuObject.file.defaults)

        first.edit(file, from: .menu(MenuObject.file.defaults), to: .menu(original))
        library.menuLayouts[.file] = []
        XCTAssertThrowsError(try first.commit())
        first.reload(file)
        first.visit(local)
        let layout = first.toolbar(local)
        var next = layout
        next.items.append(ToolbarItem("folder"))
        first.edit(local, from: .toolbar(layout), to: .toolbar(next))
        var undo = layout
        for index in undo.items.indices { undo.items[index].id = UUID() }
        first.edit(local, from: .toolbar(next), to: .toolbar(undo))
        XCTAssertTrue(first.changes.isEmpty)
        first.reset(local)
        first.reset(folder)
        library.namedWorkspaces.removeFirst()
        XCTAssertThrowsError(try first.commit())
        XCTAssertEqual(library.menuLayouts[.directory], [])
    }

    @MainActor
    func testRestoredWorkspaceDraftDoesNotBlockAnUnrelatedSave() throws {
        let library = Library.shared
        let old = (library.namedWorkspaces, library.menuLayouts)
        defer { (library.namedWorkspaces, library.menuLayouts) = old }
        let id = UUID()
        let local = [MenuPlacement(id: "open", section: .more)]
        let global = [MenuPlacement(id: "open", section: .primary)]
        library.namedWorkspaces = [NamedWorkspace(id: id, name: "test", snapshot: .init(tabs: [], active: 0),
                                                  menuOverrides: [.file: local])]
        library.menuLayouts = [.file: global, .directory: global]
        let session = LayoutDraft(workspaceID: id)
        let file = LayoutDraft.Target(workspace: true, object: .file)
        let folder = LayoutDraft.Target(workspace: false, object: .directory)
        session.visit(file)
        session.visit(folder)
        session.followGlobal(file)
        session.edit(file, from: .menu(global), to: .menu(local))
        session.reset(folder)
        library.menuLayouts[.file] = []
        XCTAssertEqual(session.changes, [folder])
        XCTAssertTrue(session.conflicts.isEmpty)
        try session.commit()
        XCTAssertEqual(library.namedWorkspaces.first?.menuOverrides?[.file], local)
        XCTAssertEqual(library.menuLayouts[.file], [])
        XCTAssertNil(library.menuLayouts[.directory])
    }

    @MainActor
    func testDraftPreservesUnknownCommandsAndRejectsInvalidOrHiddenFixedItems() throws {
        let library = Library.shared
        let old = (library.menuLayouts, library.toolbarLayout)
        defer { (library.menuLayouts, library.toolbarLayout) = old }
        let layout = ToolbarLayout(items: [.init("future"), .init("folder")])
        let unknown = MenuPlacement(id: "extension.test", section: .more)
        library.menuLayouts = [.file: [unknown]]
        library.toolbarLayout = layout
        let session = LayoutDraft(workspaceID: nil)
        let file = LayoutDraft.Target(workspace: false, object: .file)
        let bar = LayoutDraft.Target(workspace: false, object: nil)
        session.visit(file)
        session.visit(bar)
        try session.commit()
        XCTAssertEqual(library.menuLayouts[.file], [unknown])
        let base = MenuObject.file.placements(stored: session.menu(file), scene: nil)
        session.edit(file, from: .menu(base), to: .menu(base + [.init(id: "unknown", section: .primary)]))
        var changed = layout
        changed.style = .labeled
        session.edit(bar, from: .toolbar(layout), to: .toolbar(changed))
        XCTAssertThrowsError(try session.commit())
        XCTAssertEqual(library.toolbarLayout, layout)
        var entries = base
        let index = try XCTUnwrap(entries.firstIndex { $0.id == "copyName" })
        entries[index].section = .hidden
        session.edit(file, from: .menu(base), to: .menu(entries))
        XCTAssertThrowsError(try session.commit())
        entries = base
        entries.swapAt(1, 2)
        session.edit(file, from: .menu(base), to: .menu(entries))
        try session.commit()
        XCTAssertEqual(library.menuLayouts[.file]?.first, unknown)
        XCTAssertEqual(library.toolbarLayout?.items, layout.items)
        let backup = ConfigurationBackup(toolbar: library.toolbarLayout, menus: library.menuLayouts)
        let imported = try ConfigurationBackup.decode(backup.encoded(), over: .init()).configuration
        XCTAssertEqual(imported.menus[.file], entries)
        XCTAssertEqual(imported.toolbar, changed)
    }

    func testBundlePreferenceMigrationKeepsExistingValuesAndRunsOnlyOnce() {
        let defaults = UserDefaults.standard
        let previous = "app.tangorai.sugarbarn.test.previous.\(UUID())"
        let current = "app.tangorai.sugarbarn.test.current.\(UUID())"
        defer {
            defaults.removePersistentDomain(forName: previous)
            defaults.removePersistentDomain(forName: current)
        }
        let savedProxy = Data("proxy fixture".utf8)
        defaults.setPersistentDomain(["settings": Data("old".utf8), "networkProxy": savedProxy], forName: previous)
        let savedSettings = Data("new".utf8)
        defaults.setPersistentDomain(["settings": savedSettings], forName: current)

        SugarBarnStorage.migratePreferences(in: defaults, from: previous, to: current)
        let migrated = defaults.persistentDomain(forName: current)
        XCTAssertEqual(migrated?["settings"] as? Data, savedSettings)
        XCTAssertEqual(migrated?["networkProxy"] as? Data, savedProxy)
        XCTAssertEqual(defaults.persistentDomain(forName: previous)?["networkProxy"] as? Data, savedProxy)

        defaults.setPersistentDomain(["networkProxy": Data("changed in the old app".utf8)], forName: previous)
        SugarBarnStorage.migratePreferences(in: defaults, from: previous, to: current)
        XCTAssertEqual(defaults.persistentDomain(forName: current)?["networkProxy"] as? Data, savedProxy)
    }

    func testFullBackupRoundTripsEverySectionAndUsesStableEnumValues() throws {
        let folder = LocationReference(FileManager.default.temporaryDirectory)
        let connection = SSHConnection(name: "示例", source: .direct, host: "example.test", account: "user",
                                       authentication: .password, credentialID: UUID())
        let root = try RemotePath("/test")
        let workspaceID = UUID()
        let mapping = RemoteMapping(name: "映射", connectionID: connection.id, remoteRoot: root, localRoot: folder,
                                    trigger: .workspace, triggerWorkspaceID: workspaceID, readOnly: true)
        let tab = TabSnapshot(left: folder, right: nil, split: true, onRight: false,
                              leftView: PaneViewSnapshot(mode: .details, sort: .modified, ascending: false, grouping: .type,
                                                         visibleColumns: [.name, .modified], widths: [.modified: 148.123456, .name: 300],
                                                         listLayout: .thumbnails, thumbnailScale: .four),
                              leftRemote: RemoteLocation(mappingID: mapping.id, path: root))
        let menu = [MenuObject.file: [MenuPlacement(id: "copy", section: .more)]]
        let toolbar = ToolbarLayout(style: .labeled, items: [ToolbarItem("folder")])
        var modules = WorkspaceModuleLayout()
        modules.setPlacement(.right, for: .preview)
        let workspace = NamedWorkspace(id: workspaceID, name: "工作区", snapshot: .init(tabs: [tab], active: 0, namedID: workspaceID, moduleLayout: modules),
                                       menuOverrides: menu, toolbarOverride: toolbar)
        var search = AdvancedSearch()
        search.kind = .text
        search.name = "文件\\名\n\"\u{7f}\u{0}"
        search.modifiedFrom = Date(timeIntervalSinceReferenceDate: 81.1234)
        let smartFolder = SmartFolder(name: "搜索", root: folder, criteria: search)
        let action = try remoteAction(mapping: mapping, location: folder)

        var original = ConfigurationBackup(pins: [folder], favorites: [folder], smartFolders: [smartFolder],
                                           resourceLibraries: [.init(name: "项目", members: [folder], defaultMemberID: folder.id)],
                                           namedWorkspaces: [workspace], archivePresets: [.init(name: "预设", format: .encryptedZIP, target: folder, includeHidden: true)],
                                           toolbar: toolbar, menus: menu, sshConnections: [connection], remoteMappings: [mapping], remoteActions: [action],
                                           proxy: NetworkProxySettings(enabled: true, kind: .socks5, host: "localhost", port: 1080, username: "proxy"),
                                           launchAtLogin: true)
        original.general.startup = .workspace
        original.general.startupFolder = folder
        original.general.newTabLocation = .folder
        original.general.tabBarRows = 3
        original.general.showsDualBrowseRoot = true
        original.general.theme = .night
        original.general.workspaceStyle = .fluent
        original.general.tabBarUnderline = .everyRow
        original.general.detailColumns = [.created, .tags]
        original.general.fileSort = .modified
        original.general.fileSortAscending = false
        original.general.fileSortColumn = .created
        original.general.shortcuts = ["clipboardHistory": ShortcutBinding("v", .control), "sort.name": .unassigned]
        let sidebarID = SidebarIconItem.quickAccessID("standard.house")
        original.general.setSidebarIcon("folder", for: sidebarID, theme: .vscodeIcons)
        original.general.setSidebarIcon("extension:pdf", for: sidebarID, theme: .catppuccin)
        // Downloaded theme IDs can match a preference's TOML field name.
        original.general.setSidebarIcon("folder", for: SidebarIconItem.quickAccessID(folder.id),
                                        theme: FileIconTheme(rawValue: "startup"))

        let data = try original.encoded()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("startup = \"workspace\""))
        XCTAssertTrue(text.contains("new_tab_location = \"folder\""))
        XCTAssertTrue(text.contains("shows_dual_browse_root = true"))
        XCTAssertTrue(text.contains("file_sort = \"modified\""))
        XCTAssertTrue(text.contains("file_sort_column = \"created\""))
        XCTAssertFalse(text.contains("credentialID"))
        XCTAssertFalse(text.contains(connection.credentialID!.uuidString))

        let imported = try ConfigurationBackup.decode(data, over: ConfigurationBackup())
        let restored = imported.configuration
        try restored.validateReferences()
        XCTAssertEqual(imported.notices, [])
        XCTAssertTrue(imported.includesLoginItem)
        XCTAssertEqual(restored.general.startup, .workspace)
        XCTAssertEqual(restored.general.startupFolder, folder)
        XCTAssertEqual(restored.general.maximumTabBarRows, 3)
        XCTAssertEqual(restored.general.showsDualBrowseRoot, true)
        XCTAssertEqual(restored.general.detailColumns, original.general.detailColumns)
        XCTAssertEqual(restored.general.fileSort, .modified)
        XCTAssertEqual(restored.general.fileSortAscending, false)
        XCTAssertEqual(restored.general.fileSortColumn, .created)
        XCTAssertEqual(restored.general.shortcuts, original.general.shortcuts)
        XCTAssertEqual(restored.general.sidebarItemIcons, original.general.sidebarItemIcons)
        XCTAssertEqual(restored.general.theme, .night)
        XCTAssertEqual(restored.general.selectedWorkspaceStyle, .fluent)
        XCTAssertEqual(restored.general.selectedTabBarUnderline, .everyRow)
        XCTAssertEqual(restored.pins, original.pins)
        XCTAssertEqual(restored.favorites, original.favorites)
        XCTAssertEqual(restored.smartFolders, original.smartFolders)
        XCTAssertEqual(restored.resourceLibraries, original.resourceLibraries)
        XCTAssertEqual(restored.namedWorkspaces.first?.snapshot.tabs.first?.leftView?.widths, tab.leftView?.widths)
        XCTAssertEqual(restored.namedWorkspaces.first?.snapshot.tabs.first?.leftView?.listLayout, .thumbnails)
        XCTAssertEqual(restored.namedWorkspaces.first?.snapshot.tabs.first?.leftView?.thumbnailScale, .four)
        XCTAssertEqual(restored.namedWorkspaces.first?.snapshot.moduleLayout, modules)
        XCTAssertEqual(restored.namedWorkspaces.first?.menuOverrides, menu)
        XCTAssertEqual(restored.namedWorkspaces.first?.toolbarOverride, toolbar)
        XCTAssertEqual(restored.archivePresets.first?.format, .encryptedZIP)
        XCTAssertEqual(restored.toolbar, toolbar)
        XCTAssertEqual(restored.menus, menu)
        XCTAssertEqual(restored.sshConnections.first?.id, connection.id)
        XCTAssertNil(restored.sshConnections.first?.credentialID)
        XCTAssertEqual(restored.remoteMappings, [mapping])
        XCTAssertEqual(restored.remoteActions, [action])
        XCTAssertEqual(restored.proxy, original.proxy)
        XCTAssertTrue(restored.launchAtLogin)
    }

    func testImportLegacyTabUnderlineSwitchOverNewMode() throws {
        var current = ConfigurationBackup()
        current.general.tabBarUnderline = .everyRow
        for enabled in [false, true] {
            let imported = try decode("[general]\ntab_bar_underline = \(enabled)", over: current)
            XCTAssertEqual(imported.configuration.general.selectedTabBarUnderline, enabled ? .lastRow : .none)
            XCTAssertTrue(imported.notices.isEmpty)
        }
    }

    func testOldFilePreservesCurrentValuesAndReportsUnknownFields() throws {
        var current = ConfigurationBackup()
        current.general.hidden = true
        current.general.theme = .night
        current.general.workspaceStyle = .fluent
        current.general.tabBarUnderline = .lastRow
        current.general.showsDualBrowseRoot = true
        current.general.recordsClipboardHistory = false
        current.general.setSidebarIcon("folder", for: SidebarIconItem.quickAccessID("standard.house"), theme: .catppuccin)
        current.proxy = .init(enabled: true, host: "localhost", port: 8888)
        current.launchAtLogin = true

        let imported = try decode("""
        future_section = { value = 2000-01-01 }
        [general]
        hidden = false
        future_preference = nan
        [proxy]
        port = 8080
        future_proxy_option = true
        """, over: current)
        XCTAssertFalse(imported.configuration.general.hidden)
        XCTAssertEqual(imported.configuration.general.theme, .night)
        XCTAssertEqual(imported.configuration.general.selectedWorkspaceStyle, .fluent)
        XCTAssertEqual(imported.configuration.general.selectedTabBarUnderline, .lastRow)
        XCTAssertEqual(imported.configuration.general.showsDualBrowseRoot, true)
        XCTAssertFalse(imported.configuration.general.clipboardHistoryEnabled)
        XCTAssertEqual(imported.configuration.general.sidebarItemIcons, current.general.sidebarItemIcons)
        XCTAssertTrue(imported.configuration.proxy.enabled)
        XCTAssertEqual(imported.configuration.proxy.host, "localhost")
        XCTAssertEqual(imported.configuration.proxy.port, 8080)
        XCTAssertEqual(imported.notices, ["已跳过未知字段 future_section。", "已跳过未知字段 general.future_preference。", "已跳过未知字段 proxy.future_proxy_option。"])
        XCTAssertFalse(imported.includesLoginItem)
        XCTAssertTrue(imported.configuration.launchAtLogin)
        XCTAssertEqual(try decode("[general]\nhidden = true").configuration.general.selectedTheme, .standard)
    }

    func testEmptyCollectionsAndExplicitClearAreDifferentFromMissingFields() throws {
        var current = ConfigurationBackup()
        current.favorites = [LocationReference(FileManager.default.temporaryDirectory)]
        current.toolbar = .init(items: [ToolbarItem("folder")])
        current.menus = [.file: [MenuPlacement(id: "copy", section: .more)]]
        current.general.startupFolder = current.favorites.first
        current.general.fileIconTheme = .system
        current.general.shortcuts = ["copy": .unassigned]
        let restored = try decode("""
        favorites = []
        menus = {}
        clear = ["toolbar"]
        [general]
        clear = ["startup_folder", "file_icon_theme"]
        shortcuts = {}
        """, over: current).configuration

        XCTAssertTrue(restored.favorites.isEmpty)
        XCTAssertTrue(restored.menus.isEmpty)
        XCTAssertNil(restored.toolbar)
        XCTAssertNil(restored.general.startupFolder)
        XCTAssertEqual(restored.general.fileIconTheme, .vscodeIcons)
        XCTAssertEqual(restored.general.shortcuts, [:])
        let restoredFromFreshExport = try ConfigurationBackup.decode(ConfigurationBackup().encoded(), over: current).configuration
        XCTAssertNil(restoredFromFreshExport.toolbar)
        XCTAssertNil(restoredFromFreshExport.general.startupFolder)
        XCTAssertNil(restoredFromFreshExport.general.shortcuts)
    }

    @MainActor
    func testInvalidImportsNeverChangeLiveConfiguration() throws {
        let library = Library.shared
        let before = try library.configurationBackup().encoded()
        let invalidFiles = [
            Data("schema_version = 1".utf8),
            Data(header.replacingOccurrences(of: " = 1", with: " = 2").utf8),
            Data((header + "[general]\nhidden = \"false\"").utf8),
            Data((header + "[general]\nclear = [\"hidden\"]").utf8),
            Data((header + "[general]\nclear = [\"theme\"]\ntheme = \"night\"").utf8),
            Data((header + "[general]\nhidden = false\nhidden = true").utf8),
            Data([0xff, 0xff]),
            Data((header + "[proxy]\nenabled = true\nhost = \"localhost\"\nport = -1").utf8),
        ]
        for invalid in invalidFiles {
            XCTAssertThrowsError(try library.restoreConfiguration(invalid))
            XCTAssertEqual(try library.configurationBackup().encoded(), before)
        }
        var missingReference = library.configurationBackup()
        missingReference.general.hidden.toggle()
        missingReference.remoteMappings.append(RemoteMapping(name: "验证", connectionID: UUID(), remoteRoot: try RemotePath("/test")))
        XCTAssertThrowsError(try library.restoreConfiguration(missingReference.encoded()))
        XCTAssertEqual(try library.configurationBackup().encoded(), before)
    }

    @MainActor
    func testImportThroughLibraryAppliesAndPersistsSettings() throws {
        let library = Library.shared
        let settings = library.settings
        let workspace = UserDefaults.standard.data(forKey: "workspace")
        defer { library.settings = settings }
        let visible = !settings.hidden
        let file = header + "[general]\nhidden = \(visible)\n"
        _ = try library.restoreConfiguration(Data(file.utf8))
        XCTAssertEqual(library.settings.hidden, visible)
        let stored = try JSONDecoder().decode(Preferences.self, from: XCTUnwrap(UserDefaults.standard.data(forKey: "settings")))
        XCTAssertEqual(stored.hidden, visible)
        XCTAssertEqual(UserDefaults.standard.data(forKey: "workspace"), workspace)
    }

    func testImportedCredentialsAreDiscardedAndProxyCanBeRestoredWithoutPassword() throws {
        var config = ConfigurationBackup()
        var connection = SSHConnection(name: "测试", source: .direct, host: "example.test", account: "user", authentication: .password)
        connection.id = UUID()
        config.sshConnections = [connection]
        let serialized = String(decoding: try config.encoded(), as: UTF8.self)
            .replacingOccurrences(of: "ssh_connections = [{", with: "ssh_connections = [{credentialID = \"\(UUID())\", ")
        let restored = try ConfigurationBackup.decode(Data(serialized.utf8), over: .init())
        XCTAssertNil(restored.configuration.sshConnections.first?.credentialID)
        XCTAssertTrue(restored.notices.contains { $0.contains("credentialID") })
        let proxy = NetworkProxySettings(enabled: true, host: "localhost", username: "test")
        XCTAssertNotNil(try AppNetworkProxy.prepareImport(proxy, replacing: .init(), passwordLookup: { _ in nil })?.notice)
        XCTAssertNil(try AppNetworkProxy.prepareImport(proxy, replacing: .init(), passwordLookup: { _ in "fixture-password" })?.notice)
    }

    func testFilenameUsesLocalCalendarDay() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-13T17:30:00Z"))
        XCTAssertEqual(ConfigurationBackup.filename(on: now, timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))),
                       "sugarbarn-config-20261214.toml")
    }

    private func decode(_ config: String, over current: ConfigurationBackup = .init()) throws -> ConfigurationBackup.Import {
        try ConfigurationBackup.decode(Data((header + config).utf8), over: current)
    }

    private func remoteAction(mapping: RemoteMapping, location: LocationReference) throws -> RemoteAction {
        let identity = try JSONDecoder().decode(FileIdentity.self, from: Data("""
        {"device":1,"inode":18446744073709551615,"mode":16877,"size":0,
         "modifiedSeconds":0,"modifiedNanos":0,"birthSeconds":0,"birthNanos":0}
        """.utf8))
        let peer = try JSONDecoder().decode(SSHPeer.self, from: Data(#"{"host":"example.test","port":22,"account":"user"}"#.utf8))
        var task = RemoteFileTask(mappingID: mapping.id, connectionID: mapping.connectionID,
                                  connectionPeer: peer,
                                  mappingRoot: mapping.remoteRoot, direction: .download, kind: .copy, local: location,
                                  localDirectory: identity, remote: try mapping.remoteRoot.appending("file.txt"),
                                  scope: RemoteLocation(mappingID: mapping.id, path: mapping.remoteRoot))
        task.state = .completed
        task.didPublish = true
        task.legacyDigest = "verified"
        return try RemoteAction(name: "动作", completed: [task])
    }
}
