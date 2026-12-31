import AppKit
import FileCore
import Foundation
import XCTest
@testable import SugarBarn

final class WorkspaceSnapshotTests: XCTestCase {
    @MainActor
    func testDirectoryTreeSortRestoresIndependentlyOfDetailSort() throws {
        let pane = Pane(location: nil, showHidden: false)
        pane.directoryTreeOrder = DirectoryTreeOrder(criterion: .accessed, ascending: false)
        pane.setSort(.modified, ascending: true)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let snapshot = try decoder.decode(PaneViewSnapshot.self, from: encoder.encode(pane.viewSnapshot))
        let restored = Pane(location: nil, showHidden: false)
        restored.restoreView(snapshot)
        XCTAssertEqual(restored.directoryTreeOrder, pane.directoryTreeOrder)
        XCTAssertEqual(restored.sort, .modified)
        XCTAssertTrue(restored.ascending)

        var previous = snapshot
        previous.directoryTreeOrder = nil
        restored.restoreView(try decoder.decode(PaneViewSnapshot.self, from: encoder.encode(previous)))
        XCTAssertEqual(restored.directoryTreeOrder, DirectoryTreeOrder())
    }

    @MainActor
    func testDualBrowseIsTheDefaultAndLegacyTreeModeRestoresAsDualBrowse() throws {
        let browser = Browser()
        let restored = browser.restoredTab(TabSnapshot(left: nil, right: nil, split: false, onRight: false))
        XCTAssertEqual(restored.left.viewMode, .dualBrowse)
        XCTAssertTrue(restored.left.showsDualBrowse)
        XCTAssertEqual(try JSONDecoder().decode(PaneViewMode.self, from: Data(#""目录树""#.utf8)), .dualBrowse)

        let pane = Pane(location: nil, showHidden: false)
        pane.viewMode = .directoryTree
        pane.setSort(column: .created, ascending: false)
        let savedTree = try JSONEncoder().encode(pane.viewSnapshot)
        pane.viewMode = .details
        pane.setSort(.name, ascending: true)
        let savedDetails = try JSONEncoder().encode(pane.viewSnapshot)
        pane.restoreView(try JSONDecoder().decode(PaneViewSnapshot.self, from: savedTree))
        XCTAssertEqual(pane.viewMode, .directoryTree)
        XCTAssertEqual(pane.sortColumn, .created)
        XCTAssertFalse(pane.ascending)
        pane.restoreView(try JSONDecoder().decode(PaneViewSnapshot.self, from: savedDetails))
        XCTAssertEqual(pane.viewMode, .details)
        XCTAssertNil(pane.sortColumn)
    }

    @MainActor
    func testListLayoutRemainsIndependentOfWindowLayoutAndRestores() throws {
        let pane = Pane(location: nil, showHidden: false)
        XCTAssertEqual(pane.listLayout, .details)
        pane.listLayout = .thumbnails
        pane.thumbnailScale = .six
        for fixed in [PaneViewMode.directoryTree, .columns] {
            pane.viewMode = fixed
            XCTAssertFalse(pane.canChooseListLayout)
            XCTAssertEqual(pane.effectiveListLayout, .details)
            let saved = try JSONDecoder().decode(PaneViewSnapshot.self, from: JSONEncoder().encode(pane.viewSnapshot))
            let restored = Pane(location: nil, showHidden: false)
            restored.restoreView(saved)
            XCTAssertEqual(restored.viewMode, fixed)
            XCTAssertEqual(restored.listLayout, .thumbnails)
            XCTAssertEqual(restored.thumbnailScale, .six)
            for flexible in [PaneViewMode.dualBrowse, .details] {
                restored.viewMode = flexible
                XCTAssertTrue(restored.canChooseListLayout)
                XCTAssertEqual(restored.effectiveListLayout, .thumbnails)
            }
        }
    }

    @MainActor
    func testFileSortPreferenceIsSharedByAllPanes() throws {
        let browser = Browser()
        let original = browser.library.settings
        defer { browser.library.settings = original }
        browser.tab.right = Pane(initial: browser.tab.left.currentHistoryLocation, showHidden: false)
        browser.tab.split = true
        browser.pane.setSort(.modified, ascending: false, globally: true)
        XCTAssertEqual(browser.tab.left.sort, .modified)
        XCTAssertFalse(browser.tab.left.ascending)
        XCTAssertEqual(browser.tab.right?.sort, .modified)
        XCTAssertFalse(browser.tab.right?.ascending ?? true)
        let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(browser.library.settings))
        XCTAssertEqual(restored.fileSort, .modified)
        XCTAssertEqual(restored.fileSortAscending, false)
    }

    @MainActor
    func testSavedWidthsSurviveNativeTableLayoutAndResize() throws {
        let browser = Browser()
        let pane = browser.pane
        pane.viewMode = .details
        pane.columnWidths = [.name: 310, .modified: 148]
        let surface = FileSurface(browser: browser, pane: pane, entries: [], selection: [], extensions: true,
            checkboxes: false, search: false, sort: .name, ascending: true, visibleColumns: [.modified], columnWidths: pane.columnWidths,
            grouping: .none, renameRequest: 0, focusRequest: 0, revealSelection: 0, scrollRequest: 0, marked: [])
        let coordinator = surface.makeCoordinator()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 840, height: 400))
        coordinator.makeTable(in: scroll)
        coordinator.apply(surface)
        let table = try XCTUnwrap(scroll.documentView as? NSTableView)
        scroll.setFrameSize(NSSize(width: 990, height: 400))
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(table.tableColumn(withIdentifier: .init("name"))?.width, 310)
        XCTAssertEqual(table.tableColumn(withIdentifier: .init("modified"))?.width, 148)
    }

    @MainActor
    func testDetailPreferencesAreInheritedAndPaneOverrideSurvivesSnapshot() throws {
        let library = Library.shared
        let original = library.settings
        defer { library.settings = original }
        library.settings = try JSONDecoder().decode(Preferences.self, from: Data(
            #"{"startup":"主页","keys":"Mac","terminalShortcut":"⌃反引号","hidden":false,"extensions":true,"checkboxes":false}"#.utf8
        ))
        XCTAssertNil(library.settings.detailColumns)
        XCTAssertNotEqual(library.settings.cachesFolderSizes, true)
        XCTAssertTrue(SidebarSection.allCases.allSatisfy { library.settings.showsSidebar($0) })

        let pane = Pane(location: nil, showHidden: false)
        XCTAssertEqual(pane.visibleColumns, DetailColumn.defaultColumns)
        library.settings.detailColumns = [.created, .location]
        XCTAssertEqual(pane.visibleColumns, [.created, .location])
        pane.visibleColumns = [.tags]
        let restored = Pane(location: nil, showHidden: false)
        restored.restoreView(pane.viewSnapshot)
        XCTAssertEqual(restored.visibleColumns, [.tags])
        restored.columnOverride = nil
        XCTAssertEqual(restored.visibleColumns, [.created, .location])
    }

    func testDecodesWorkspaceSavedBeforeViewSettings() throws {
        let data = Data(#"{"tabs":[{"split":false,"onRight":false}],"active":0}"#.utf8)
        let snapshot = try JSONDecoder().decode(WorkspaceSnapshot.self, from: data)
        XCTAssertEqual(snapshot.tabs.count, 1)
        XCTAssertNil(snapshot.tabs[0].leftView)
        XCTAssertNil(snapshot.namedID)
        XCTAssertNil(snapshot.moduleLayout)
    }

    @MainActor
    func testNamedWorkspaceKeepsItsLayoutOrderAcrossSwitchAndTemporaryCollapse() throws {
        let browser = Browser()
        let library = browser.library
        let savedWorkspaces = library.namedWorkspaces
        let last = library.workspace
        defer { library.namedWorkspaces = savedWorkspaces; library.workspace = last }

        var firstLayout = WorkspaceModuleLayout.productDefault
        firstLayout.setPlacement(.right, for: .preview)
        firstLayout.setPlacement(.right, for: .inspector)
        firstLayout.setPlacement(.bottom, for: .terminal)
        firstLayout.move(.inspector, by: -1)
        browser.configureWorkspaceModules(firstLayout)
        browser.saveNamedWorkspace("modules-" + UUID().uuidString)
        let first = try XCTUnwrap(library.namedWorkspaces.first { $0.id == browser.workspaceID })
        browser.hideWorkspaceModule(.inspector)
        XCTAssertEqual(browser.visibleWorkspaceModules(in: .right), [.preview])
        XCTAssertEqual(browser.workspaceSnapshot().moduleLayout?.right, [.inspector, .preview])

        browser.saveNamedWorkspace("modules-" + UUID().uuidString)
        let second = try XCTUnwrap(library.namedWorkspaces.first { $0.id == browser.workspaceID })
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(second.snapshot.namedID, second.id)
        browser.configureWorkspaceModules(.productDefault, clearTransient: true)
        let defaultLayout = try XCTUnwrap(library.namedWorkspaces.first { $0.id == second.id })
        XCTAssertNil(defaultLayout.snapshot.moduleLayout)

        browser.openWorkspace(first)
        XCTAssertEqual(browser.visibleWorkspaceModules(in: .right), [.inspector, .preview])
        XCTAssertEqual(browser.visibleWorkspaceModules(in: .bottom), [.terminal])
        browser.showingInspector = true
        browser.bottom = .terminal
        browser.openWorkspace(defaultLayout)
        XCTAssertFalse(browser.moduleInspectorVisible)
        XCTAssertFalse(browser.moduleTerminalVisible)
    }

    @MainActor
    func testSavingTabsFromAnOlderWindowKeepsTheCurrentNamedLayout() throws {
        let first = Browser()
        let library = first.library
        let savedWorkspaces = library.namedWorkspaces
        let last = library.workspace
        defer { library.namedWorkspaces = savedWorkspaces; library.workspace = last }

        first.workspaceID = nil
        var initialLayout = WorkspaceModuleLayout.productDefault
        initialLayout.setPlacement(.right, for: .preview)
        first.configureWorkspaceModules(initialLayout)
        let name = "modules-" + UUID().uuidString
        first.saveNamedWorkspace(name)
        let original = try XCTUnwrap(library.namedWorkspaces.first { $0.id == first.workspaceID })
        let older = Browser()
        older.openWorkspace(original)
        XCTAssertEqual(older.workspaceModules, initialLayout)

        var updatedLayout = initialLayout
        updatedLayout.setPlacement(.bottom, for: .inspector)
        first.configureWorkspaceModules(updatedLayout)
        older.openTab(nil)
        older.pane.viewMode = .details
        older.pane.listLayout = .icons
        older.saveNamedWorkspace(name, replacing: original.id)

        let saved = try XCTUnwrap(library.namedWorkspaces.first { $0.id == original.id })
        XCTAssertEqual(saved.snapshot.moduleLayout, updatedLayout)
        XCTAssertEqual(saved.snapshot.tabs.count, original.snapshot.tabs.count + 1)
        XCTAssertEqual(saved.snapshot.tabs.last?.leftView?.mode, .details)
        XCTAssertEqual(saved.snapshot.tabs.last?.leftView?.listLayout, .icons)
        XCTAssertEqual(library.workspace?.moduleLayout, updatedLayout)
        first.openWorkspace(saved)
        XCTAssertEqual(first.workspaceModules, updatedLayout)
    }

    @MainActor
    func testRestoresBothViewsAndKeepsMissingDirectoryConfinedToItsPane() throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = try FileOperations.create(in: root, name: "disconnected", isDirectory: true)
        let available = LocationReference(root)
        let unavailable = LocationReference(missing)
        let left = PaneViewSnapshot(mode: .icons, sort: .size, ascending: false, grouping: .type,
                                    visibleColumns: [.size], widths: [.name: 214])
        let right = PaneViewSnapshot(mode: .details, sort: .modified, ascending: true, grouping: .none,
                                     visibleColumns: [.modified, .size], widths: [.name: 310, .modified: 148])
        let snapshot = WorkspaceSnapshot(tabs: [
            TabSnapshot(left: available, right: unavailable, split: true, onRight: true, leftView: left, rightView: right),
            TabSnapshot(left: available, right: nil, split: false, onRight: false)
        ], active: 0, namedID: UUID())
        let encoded = try JSONEncoder().encode(snapshot)
        try FileManager.default.removeItem(at: missing)
        let browser = Browser()
        let originalSettings = browser.library.settings
        defer { browser.library.settings = originalSettings }
        var globalSettings = originalSettings
        globalSettings.fileSort = .name
        globalSettings.fileSortAscending = true
        globalSettings.fileSortColumn = nil
        browser.library.settings = globalSettings
        browser.restoreWorkspace(try JSONDecoder().decode(WorkspaceSnapshot.self, from: encoded))

        XCTAssertEqual(browser.tabs.count, 2)
        XCTAssertEqual(browser.activeID, browser.tabs[0].id)
        XCTAssertTrue(browser.tab.split)
        XCTAssertTrue(browser.tab.onRight)
        XCTAssertEqual(browser.workspaceID, snapshot.namedID)
        XCTAssertEqual(browser.tab.left.directory?.path, root.path)
        XCTAssertEqual(browser.tabs[1].left.directory?.path, root.path)
        XCTAssertNil(browser.pane.directory)
        XCTAssertTrue(browser.pane.message?.contains("离线") == true)
        XCTAssertEqual(browser.tab.left.viewMode, .details)
        XCTAssertEqual(browser.tab.left.listLayout, .icons)
        XCTAssertEqual(browser.tab.left.sort, .name)
        XCTAssertTrue(browser.tab.left.ascending)
        XCTAssertEqual(browser.pane.sort, .name)
        XCTAssertEqual(browser.pane.columnWidths[.name], 310)

        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: false)
        browser.refreshVolumes()
        XCTAssertEqual(browser.pane.directory?.path, missing.path)
        XCTAssertEqual(browser.pane.viewMode, .details)
        XCTAssertEqual(browser.pane.columnWidths[.modified], 148)
    }
}
