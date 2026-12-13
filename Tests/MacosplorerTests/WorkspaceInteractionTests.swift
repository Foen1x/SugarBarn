import AppKit
import FileCore
import XCTest
@testable import Macosplorer

final class WorkspaceInteractionTests: XCTestCase {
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
}
