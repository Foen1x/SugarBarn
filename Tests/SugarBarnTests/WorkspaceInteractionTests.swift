import AppKit
import FileCore
import XCTest
@testable import SugarBarn

final class WorkspaceInteractionTests: XCTestCase {
    @MainActor
    func testClosingLastTabLeavesABrowserTabInTheSameWindow() throws {
        _ = NSApplication.shared
        let browser = Browser()
        let savedWorkspace = browser.library.workspace
        defer { browser.library.workspace = savedWorkspace }
        let onlyTab = BrowserTab(nil, hidden: false)
        browser.tabs = [onlyTab]
        browser.activeID = onlyTab.id
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        browser.window = window
        defer { window.close() }

        browser.closeTab(onlyTab)

        XCTAssertFalse(onlyTab.left.observing)
        XCTAssertTrue(browser.window === window)
        XCTAssertEqual(browser.tabs.count, 1)
        XCTAssertNotEqual(browser.activeID, onlyTab.id)
        XCTAssertEqual(browser.tab.left.location, browser.defaultLocation)
    }

    @MainActor
    func testRemovedPanesStopAcceptingSurfaceUpdates() {
        let browser = Browser()
        let savedWorkspace = browser.library.workspace
        defer { browser.library.workspace = savedWorkspace }
        let tab = BrowserTab(nil, hidden: false)
        let other = BrowserTab(nil, hidden: false)
        browser.tabs = [tab, other]
        browser.activeID = tab.id
        browser.updateTabActivity()
        browser.toggleSplit()
        let right = tab.right
        browser.toggleSplit()
        XCTAssertEqual(right?.observing, false)
        browser.closeTab(tab)
        XCTAssertFalse(tab.left.observing)
        XCTAssertTrue(other.left.observing)
        browser.restoreWorkspace(browser.workspaceSnapshot())
        XCTAssertFalse(other.left.observing)
        XCTAssertTrue(browser.pane.observing)
    }

    @MainActor
    func testExternalFileBrowserRequestsOpenFoldersAndRevealFilesTogether() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("Folder", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let first = root.appendingPathComponent("first.txt")
        let second = root.appendingPathComponent("second.txt")
        try Data().write(to: first)
        try Data().write(to: second)
        let listed = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let listedFirst = try XCTUnwrap(listed.first { $0.lastPathComponent == first.lastPathComponent })
        let listedSecond = try XCTUnwrap(listed.first { $0.lastPathComponent == second.lastPathComponent })
        let listedFolder = try XCTUnwrap(listed.first { $0.lastPathComponent == folder.lastPathComponent })
        let listedRoot = listedFolder.deletingLastPathComponent()

        let targets = FileBrowserRequests.destinations(for: [first, folder, second], reveal: false)
        XCTAssertEqual(targets.map(\.directory.path), [listedRoot.path, listedFolder.path])
        XCTAssertEqual(targets.map(\.selection), [[listedFirst.path, listedSecond.path], []])

        let reveal = FileBrowserRequests.destinations(for: [folder, first], reveal: true)
        XCTAssertEqual(reveal.map(\.directory.path), [listedRoot.path])
        XCTAssertEqual(reveal.map(\.selection), [[listedFolder.path, listedFirst.path]])

        let alias = root.appendingPathComponent("Alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: folder)
        let inside = folder.appendingPathComponent("Inside.txt")
        try Data().write(to: inside)
        let throughAlias = FileBrowserRequests.destinations(for: [alias.appendingPathComponent("Inside.txt")], reveal: true)
        XCTAssertEqual(throughAlias.map(\.directory.path), [listedFolder.path])
        XCTAssertEqual(throughAlias.map(\.selection), [[listedFolder.appendingPathComponent(inside.lastPathComponent).path]])
    }

    @MainActor
    func testFileTreeSortsEachLevelAndSidebarSelectionReanchorsDualBrowse() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("C-folder", isDirectory: true)
        let child = folder.appendingPathComponent("Y-folder", isDirectory: true)
        try manager.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: root.appendingPathComponent("B-folder"), withIntermediateDirectories: false)
        for url in [root.appendingPathComponent("Z.txt"), root.appendingPathComponent("A.txt"),
                    folder.appendingPathComponent("Z.txt"), folder.appendingPathComponent("A.txt")] {
            try Data().write(to: url)
        }
        let pane = Pane(location: LocationReference(root), showHidden: false)
        let listedFolder = try XCTUnwrap(manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [])
            .first { $0.lastPathComponent == folder.lastPathComponent })
        pane.navigate(LocationReference(listedFolder))
        XCTAssertEqual(pane.dualBrowseRoot?.path, root.path)
        pane.navigate(LocationReference(folder), startsBrowseRoot: true)
        XCTAssertEqual(pane.dualBrowseRoot?.path, folder.path)
        pane.navigate(LocationReference(child))
        XCTAssertEqual(pane.dualBrowseRoot?.path, folder.path)
        pane.jump(1)
        XCTAssertEqual(pane.dualBrowseRoot?.path, root.path)

        pane.navigate(LocationReference(root))
        pane.viewMode = .details
        pane.setSort(.name, ascending: false)
        for _ in 0..<100 where pane.rows.count != 4 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(pane.rows.map(\.name), ["C-folder", "B-folder", "Z.txt", "A.txt"])
        pane.viewMode = .directoryTree
        let entry = try XCTUnwrap(pane.rows.first)
        pane.setTreeExpanded(entry, expanded: true)
        for _ in 0..<100 where pane.rows.count != 7 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(pane.rows.map(\.name), ["C-folder", "Y-folder", "Z.txt", "A.txt", "B-folder", "Z.txt", "A.txt"])
        let childRow = try XCTUnwrap(pane.rows.first { $0.name == child.lastPathComponent })
        XCTAssertEqual(pane.presentation.treeRows?[childRow.id]?.depth, 1)
        pane.setSort(.name, ascending: true)
        XCTAssertEqual(pane.rows.map(\.name), ["B-folder", "C-folder", "Y-folder", "A.txt", "Z.txt", "A.txt", "Z.txt"])
        pane.setTreeExpanded(entry, expanded: false)
        XCTAssertEqual(pane.rows.map(\.name), ["B-folder", "C-folder", "A.txt", "Z.txt"])
        pane.setTreeExpanded(entry, expanded: true)
        XCTAssertEqual(pane.rows.map(\.name), ["B-folder", "C-folder", "Y-folder", "A.txt", "Z.txt", "A.txt", "Z.txt"])
    }

    @MainActor
    func testClosedTreeBranchInvalidatesCachedChildrenAfterDirectoryChanges() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let visible = root.appendingPathComponent("Folder", isDirectory: true)
        let hidden = root.appendingPathComponent(".hidden", isDirectory: true)
        let package = root.appendingPathComponent("Package.app", isDirectory: true)
        for url in [visible, hidden, package] { try manager.createDirectory(at: url, withIntermediateDirectories: false) }
        try Data().write(to: root.appendingPathComponent("File.txt"))

        let outline = DirectoryOutline(reader: DirectoryTreeOrder().reader)
        outline.setExpanded(root, expanded: true, showHidden: false)
        for _ in 0..<100 where outline.isLoading(root.path) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(outline.children(of: root.path).map(\.name), ["Folder"])

        outline.setExpanded(root, expanded: false, showHidden: false)
        try manager.moveItem(at: visible, to: root.appendingPathComponent("Renamed", isDirectory: true))
        for _ in 0..<150 where !outline.children(of: root.path).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(outline.children(of: root.path).isEmpty)
        outline.setExpanded(root, expanded: true, showHidden: false)
        for _ in 0..<100 where outline.isLoading(root.path) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(outline.children(of: root.path).map(\.name), ["Renamed"])
        outline.refresh(showHidden: true)
        for _ in 0..<100 where outline.isLoading(root.path) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(Set(outline.children(of: root.path).map(\.name)), [".hidden", "Renamed"])
    }

    @MainActor
    func testRecentFolderDropUsesMostRecentVisitAndRespectsRecentAccessSetting() {
        let library = Library.shared
        let oldSettings = library.settings
        let previousFolders = library.recentFolders
        defer {
            library.settings = oldSettings
            library.recentFolders = previousFolders
        }
        library.settings = Preferences()
        library.recentFolders = []
        let first = LocationReference(URL(fileURLWithPath: "/tmp/first-folder"))
        let second = LocationReference(URL(fileURLWithPath: "/tmp/second-folder"))
        library.recordFolderVisit(first)
        library.recordFolderVisit(second)
        library.recordFolderVisit(first)
        XCTAssertEqual(library.recentFolders, [first, second])

        let browser = Browser()
        browser.beginStackDrag([FileReference(URL(fileURLWithPath: "/tmp/fixture.txt"))])
        XCTAssertTrue(browser.showsRecentFolderDrop)
        library.settings.showsRecentFoldersDuringDrag = false
        XCTAssertFalse(browser.showsRecentFolderDrop)
        library.settings.showsRecentFoldersDuringDrag = true
        library.settings.hiddenQuickAccess = ["recentFiles"]
        XCTAssertFalse(browser.showsRecentFolderDrop)
        library.recordFolderVisit(second)
        XCTAssertEqual(library.recentFolders, [first, second])
    }

    @MainActor
    func testTabCacheExpiresInBackgroundAndRestoresSelectionAndView() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("first.txt")
        try Data().write(to: file)

        let browser = Browser()
        let settings = browser.library.settings
        let workspace = browser.library.workspace
        defer {
            browser.library.settings = settings
            browser.library.workspace = workspace
        }
        browser.library.settings.tabCacheLifetime = .oneMinute
        browser.restoreWorkspace(WorkspaceSnapshot(tabs: [
            TabSnapshot(left: LocationReference(root), right: nil, split: false, onRight: false),
            TabSnapshot(left: LocationReference(root), right: nil, split: false, onRight: false)
        ], active: 0))
        let original = browser.tab
        let next = browser.tabs[1]
        XCTAssertTrue(next.left.rows.isEmpty)
        for _ in 0..<100 where original.left.rows.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let first = try XCTUnwrap(original.left.rows.first)
        original.left.select(paths: [first.id])
        original.left.setGrouping(.type)
        original.left.offsets[original.left.surfaceLayout] = CGPoint(x: 0, y: 120)

        browser.activateTab(next)
        let hiddenSince = try XCTUnwrap(original.inactiveSince)
        browser.scheduleTabExpiry(now: hiddenSince + .seconds(59))
        XCTAssertFalse(original.isSleeping)
        XCTAssertEqual(original.left.rows.count, 1)
        browser.scheduleTabExpiry(now: hiddenSince + .seconds(60))
        XCTAssertTrue(original.isSleeping)
        XCTAssertTrue(original.left.rows.isEmpty)
        XCTAssertFalse(next.isSleeping)

        let second = root.appendingPathComponent("second.txt")
        try Data().write(to: second)
        browser.activateTab(original)
        XCTAssertFalse(original.isSleeping)
        for _ in 0..<100 where original.left.rows.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(original.left.rows.map(\.name), ["first.txt", "second.txt"])
        XCTAssertEqual(original.left.selection, [first.id])
        XCTAssertEqual(original.left.grouping, .type)
        XCTAssertEqual(original.left.offsets[original.left.surfaceLayout]?.y, 120)
    }

    @MainActor
    func testSearchPublishesAllMatchesAndKeepsLatestSortAcrossBatches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<600 {
            try Data().write(to: root.appendingPathComponent("match-\(index).txt"))
        }
        let pane = Pane(location: LocationReference(root), showHidden: false)
        pane.applySearch("match", scope: .recursive)
        pane.setSort(.name, ascending: false)
        for _ in 0..<300 where pane.searching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(pane.searching)
        XCTAssertEqual(pane.rows.count, 600)
        XCTAssertEqual(pane.rows.first?.name, "match-599.txt")
        XCTAssertEqual(pane.rows.last?.name, "match-0.txt")
        XCTAssertEqual(pane.presentation.indexes.count, 600)
    }

    func testSidebarOrderRestoresPreferencesAndIgnoresTheLegacyHomePanel() throws {
        var settings = Preferences()
        let defaultOrder = settings.orderedSidebarSections
        XCTAssertEqual(defaultOrder.suffix(2), [.locations, .network])
        settings.sidebarSectionOrder = [.network, .home, .quickAccess, .network]
        settings.hiddenSidebarSections = [.home, .network]
        let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.orderedSidebarSections, [.network, .quickAccess] + defaultOrder.filter {
            $0 != .network && $0 != .quickAccess
        })
        XCTAssertFalse(restored.showsSidebar(.network))
    }

    @MainActor
    func testRecentFilesParticipatesInHistoryAndRestoresFromWorkspace() throws {
        let browser = Browser()
        let library = browser.library
        let previous = library.workspace
        defer { library.workspace = previous }
        browser.go(FileManager.default.homeDirectoryForCurrentUser)
        let originalDirectory = browser.pane.directory
        browser.pane.applySearch("", scope: .recursive)
        browser.showRecentFiles()
        XCTAssertTrue(browser.pane.isRecentFiles)
        XCTAssertTrue(browser.pane.sortsByRecentAccess)
        XCTAssertTrue(browser.pane.filtersCurrentItemsOnly)
        XCTAssertEqual(browser.pane.scope, .current)
        browser.pane.applySearch("test", scope: .current)
        XCTAssertTrue(browser.stepHistory(backward: true))
        XCTAssertEqual(browser.pane.directory, originalDirectory)
        XCTAssertEqual(browser.pane.scope, .recursive)
        XCTAssertTrue(browser.stepHistory(backward: false))
        XCTAssertTrue(browser.pane.isRecentFiles)
        let saved = browser.snapshot(browser.tab)
        let restored = browser.restoredTab(saved)
        XCTAssertTrue(restored.left.isRecentFiles)
        XCTAssertTrue(restored.left.sortsByRecentAccess)
        XCTAssertFalse(restored.left.canBack)
        XCTAssertTrue(library.shortcutActions.contains { $0.id == "recentFiles" })
        XCTAssertFalse(library.shortcutActions.contains { $0.id == "home" })
    }

    @MainActor
    func testRecentFilesSortSurvivesReturningToTheListAndRestoringWorkspace() throws {
        let browser = Browser()
        let previous = browser.library.workspace
        defer { browser.library.workspace = previous }
        browser.go(FileManager.default.homeDirectoryForCurrentUser)
        browser.pane.setSort(.name, ascending: true)
        browser.showRecentFiles()
        browser.pane.setSort(.size, ascending: false)
        XCTAssertTrue(browser.stepHistory(backward: true))
        XCTAssertEqual(browser.pane.sort, .name)
        XCTAssertTrue(browser.pane.ascending)
        XCTAssertTrue(browser.stepHistory(backward: false))
        XCTAssertFalse(browser.pane.sortsByRecentAccess)
        XCTAssertEqual(browser.pane.sort, .size)

        let saved = browser.snapshot(browser.tab)
        let decoded = try JSONDecoder().decode(TabSnapshot.self, from: JSONEncoder().encode(saved))
        let restored = browser.restoredTab(decoded)
        XCTAssertFalse(restored.left.sortsByRecentAccess)
        XCTAssertEqual(restored.left.sort, .size)
        XCTAssertFalse(restored.left.ascending)
    }

    @MainActor
    func testNewTabAndSplitStartAtRecentFilesWithoutAnExtraHistoryEntry() throws {
        let browser = Browser()
        let library = browser.library
        let settings = library.settings
        let workspace = library.workspace
        defer { library.settings = settings; library.workspace = workspace }
        browser.showRecentFiles()
        library.settings.newTabLocation = .previousTab
        browser.newTab()
        XCTAssertTrue(browser.tab.left.isRecentFiles)
        XCTAssertFalse(browser.tab.left.canBack)
        browser.toggleSplit()
        let right = try XCTUnwrap(browser.tab.right)
        XCTAssertTrue(right.isRecentFiles)
        XCTAssertFalse(right.canBack)
    }

    @MainActor
    func testNewTabUsesItsLeftNeighborOrConfiguredFolder() throws {
        let browser = Browser()
        let original = browser.library.settings
        let workspace = browser.library.workspace
        defer { browser.library.settings = original; browser.library.workspace = workspace }
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let left = try FileOperations.create(in: root, name: "left", isDirectory: true)
        let right = try FileOperations.create(in: root, name: "right", isDirectory: true)
        browser.openTab(LocationReference(left))
        let source = browser.tab
        browser.openTab(LocationReference(right), activate: false)
        let last = try XCTUnwrap(browser.tabs.last)
        browser.toggleSplit()
        browser.switchPane()
        browser.go(right)
        browser.library.settings.newTabLocation = .previousTab
        browser.newTab()
        XCTAssertEqual(browser.pane.location?.url.path, left.path)
        XCTAssertEqual(browser.tabs.suffix(3).map(\.id), [source.id, browser.activeID, last.id])
        browser.library.settings.newTabLocation = .folder
        browser.library.settings.newTabFolder = LocationReference(right)
        browser.newTab()
        XCTAssertEqual(browser.pane.location?.url.path, right.path)
    }

    @MainActor
    func testReenteringSameAddressRetainsSelectionAndSearch() async throws {
        let browser = Browser()
        let workspace = browser.library.workspace
        defer { browser.library.workspace = workspace }
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try FileOperations.create(in: root, name: "selected.txt", isDirectory: false)
        browser.go(root)
        let pane = browser.pane
        for _ in 0..<90 where pane.rows.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        pane.applySearch("selected", scope: .current)
        let selected = try XCTUnwrap(pane.rows.first)
        pane.select(paths: [selected.id])
        XCTAssertEqual(pane.selection, [selected.id])
        let revision = pane.listingRevision
        try await browser.openAddress(root.path + "/")
        XCTAssertEqual(pane.listingRevision, revision)
        XCTAssertEqual(pane.selection, [selected.id])
        XCTAssertEqual(pane.filter, "selected")
    }

    @MainActor
    func testQuickAccessPersistsMixedOrderingAndRestoresBuiltIn() throws {
        let library = Library.shared
        let original = library.settings
        let pins = library.pins
        defer { library.settings = original; library.pins = pins }
        library.settings.quickAccessOrder = nil
        library.settings.hiddenQuickAccess = nil
        library.pins = []
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let builtIn = try XCTUnwrap(library.quickAccessItems.first { $0.url != nil })
        library.setQuickAccessHidden(true, item: builtIn)
        XCTAssertFalse(library.visibleQuickAccessItems.contains { $0.id == builtIn.id })
        library.addQuickAccessFolder(try XCTUnwrap(builtIn.url))
        XCTAssertTrue(library.visibleQuickAccessItems.contains { $0.id == builtIn.id })
        library.addQuickAccessFolder(root, beside: builtIn.id, after: false)
        XCTAssertEqual(library.visibleQuickAccessItems.dropFirst().first?.url?.path, root.path)
        library.addQuickAccessFolder(root)
        XCTAssertEqual(library.pins.count, 1)
        library.moveQuickAccess(builtIn.id, beside: root.path, after: false)
        XCTAssertEqual(library.visibleQuickAccessItems.dropFirst().first?.id, builtIn.id)
    }

    @MainActor
    func testRecentFilesCanBeMovedAndHiddenAsBuiltInQuickAccessItem() throws {
        let browser = Browser()
        let library = browser.library
        let settings = library.settings
        defer { library.settings = settings }
        let firstFolder = try XCTUnwrap(library.quickAccessItems.first { $0.url != nil })
        library.settings.quickAccessOrder = [firstFolder.id]
        library.settings.hiddenQuickAccess = nil
        let recent = try XCTUnwrap(library.visibleQuickAccessItems.first)
        XCTAssertEqual(recent.id, "recentFiles")
        let down = try XCTUnwrap(browser.quickAccessMenu(recent).all.first { $0.key == "down" })
        down.perform()
        XCTAssertEqual(library.settings.quickAccessOrder?.prefix(2), [firstFolder.id, recent.id])
        let hide = try XCTUnwrap(browser.quickAccessMenu(recent).all.first { $0.key == "unpin" })
        XCTAssertEqual(hide.title, "隐藏")
        hide.perform()
        XCTAssertFalse(library.visibleQuickAccessItems.contains { $0.id == recent.id })
        let reveal = try XCTUnwrap(browser.quickAccessControls.all.first { $0.key == "showQuickAccess." + recent.id })
        reveal.perform()
        XCTAssertEqual(library.visibleQuickAccessItems.prefix(2).map(\.id), [firstFolder.id, recent.id])
    }

    @MainActor
    func testShortcutOverrideAndClearedShortcutRoundTrip() throws {
        var settings = Preferences()
        settings.keys = .windows
        XCTAssertEqual(settings.shortcut(for: "rename"), .init("f2"))
        XCTAssertEqual(settings.shortcut(for: "copy"), .init("c", .control))
        settings.shortcuts = ["newTab": .init("t", [.command, .option]), "copy": .unassigned]
        let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(restored.matchesShortcut(.init("t", [.command, .option]), action: "newTab"))
        XCTAssertFalse(restored.matchesShortcut(.init("t", .command), action: "newTab"))
        XCTAssertFalse(restored.matchesShortcut(.init("c", .control), action: "copy"))
        let actions = Library.shared.shortcutActions
        XCTAssertEqual(Set(actions.map(\.id)).count, actions.count)
        XCTAssertTrue(actions.contains { $0.id == "column.created" })
        XCTAssertTrue(actions.contains { $0.id == "context.download" })
    }

    @MainActor
    func testShortcutChangesRejectConflictsAndIgnoreRemovedActionBindings() throws {
        let library = Library.shared
        let original = library.settings
        defer { library.settings = original }
        var settings = Preferences()
        let chord = ShortcutBinding("c", .control)
        settings.shortcuts = ["workspace.\(UUID())": chord, "newTab": chord]
        library.settings = settings
        XCTAssertEqual(library.shortcutActions(for: chord, using: settings).map(\.id), ["newTab"])
        XCTAssertThrowsError(try library.updateShortcuts { $0.keys = .windows })
        XCTAssertEqual(library.settings.keys, .mac)
        XCTAssertTrue(chord.reservedForTextEditing)
        XCTAssertTrue(ShortcutBinding("c", .command).reservedForTextEditing)
        XCTAssertFalse(ShortcutBinding("l", [.command, .option]).reservedForTextEditing)

        try library.updateShortcuts { $0.shortcuts = ["newTab": .unassigned, "refresh": .init("t", .command)] }
        XCTAssertThrowsError(try library.updateShortcuts { $0.shortcuts?["newTab"] = nil })
        XCTAssertEqual(library.settings.shortcut(for: "newTab"), .unassigned)
    }

    @MainActor
    func testSelectAllCommandUsesVisibleRemoteRows() throws {
        let browser = Browser()
        let library = browser.library
        let original = library.settings
        defer { library.settings = original }
        let location = RemoteLocation(mappingID: UUID(), path: try RemotePath("/test"))
        let entries = try JSONDecoder().decode([RemoteDirectoryEntry].self, from: Data("""
        [{"path":"/test/visible","attributes":{}},{"path":"/test/.hidden","attributes":{}}]
        """.utf8))
        browser.pane.navigate(remote: location)
        browser.pane.showRemoteContents(entries, at: location)
        for showHidden in [false, true] {
            library.settings.hidden = showHidden
            let command = try XCTUnwrap(browser.searchableActions(includeContext: false)
                .first { $0.id == "selectAll" }?.command)
            XCTAssertTrue(command.enabled)
            command.perform()
            XCTAssertEqual(browser.pane.remoteSelection, Set(entries.prefix(showHidden ? 2 : 1).map(\.path)))
        }
    }

    @MainActor
    func testInvalidRemoteAddressAndStaleMappingChoiceKeepCurrentPane() async throws {
        let browser = Browser()
        let library = browser.library
        let workspace = library.workspace
        let maps = library.remoteMappings
        defer { library.workspace = workspace; library.remoteMappings = maps }
        let current = browser.pane
        do {
            try await browser.openAddress("sftp://")
            XCTFail("Invalid URI was accepted")
        } catch { XCTAssertFalse(error is CancellationError) }
        XCTAssertTrue(browser.pane === current)

        let mapping = RemoteMapping(name: "Test", connectionID: UUID(), remoteRoot: try RemotePath("/test"), enabled: true)
        library.remoteMappings.append(mapping)
        let revision = current.scrollRequest
        browser.navigate(nil)
        browser.openRemoteAddress(mapping.remoteRoot, mapping: mapping, paneID: current.id, navigation: revision)
        XCTAssertTrue(current.isHome)
    }

    @MainActor
    func testQuickAccessMenuRestoresBuiltInsAndRemovingPinClearsOrder() throws {
        let browser = Browser()
        let library = browser.library
        let original = library.settings
        let pins = library.pins
        defer { library.settings = original; library.pins = pins }
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let builtIn = try XCTUnwrap(library.quickAccessItems.first { $0.pin == nil && $0.url != nil })
        library.setQuickAccessHidden(true, item: builtIn)
        let command = try XCTUnwrap(browser.quickAccessControls.all.first { $0.key == "showQuickAccess." + builtIn.id })
        command.perform()
        XCTAssertFalse(library.isQuickAccessHidden(builtIn))
        library.addQuickAccessFolder(root, beside: builtIn.id)
        let pin = try XCTUnwrap(library.pins.first { $0.url.path == root.path })
        XCTAssertTrue(library.settings.quickAccessOrder?.contains(pin.id) == true)
        library.removeQuickAccessFolder(pin)
        XCTAssertFalse(library.settings.quickAccessOrder?.contains(pin.id) == true)
    }

    @MainActor
    func testPinnedFolderKeepsThemeIconsWhenItsParentMoves() throws {
        let library = Library.shared
        let original = library.settings
        let pins = library.pins
        defer { library.settings = original; library.pins = pins }
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try FileOperations.create(in: root, name: "source", isDirectory: true)
        let folder = try FileOperations.create(in: source, name: "pinned", isDirectory: true).resolvingSymlinksInPath()
        library.addQuickAccessFolder(folder, beside: "recentFiles", after: true)
        let oldID = SidebarIconItem.quickAccessID(folder.path)
        library.settings.setSidebarIcon("folder", for: oldID, theme: .vscodeIcons)
        library.settings.setSidebarIcon("file", for: oldID, theme: .catppuccin)

        let destination = root.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.moveItem(at: source, to: destination)
        library.followMovedQuickAccessFolders([(source, destination)])

        let moved = destination.appendingPathComponent("pinned", isDirectory: true).resolvingSymlinksInPath()
        let pin = try XCTUnwrap(library.pins.first { $0.id == moved.path })
        let movedID = SidebarIconItem.quickAccessID(pin.id)
        XCTAssertNil(library.settings.sidebarItemIcons?[oldID])
        XCTAssertEqual(library.settings.sidebarIcon(for: movedID, theme: .vscodeIcons), "folder")
        XCTAssertEqual(library.settings.sidebarIcon(for: movedID, theme: .catppuccin), "file")
        XCTAssertTrue(library.settings.quickAccessOrder?.contains(pin.id) == true)
        library.removeQuickAccessFolder(pin)
        XCTAssertNil(library.settings.sidebarItemIcons?[movedID])
    }
}
