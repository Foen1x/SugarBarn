import XCTest
import FileCore
@testable import SugarBarn

final class CommandLayoutTests: XCTestCase {
    func testDirectoryTreePrecedesDetailsInDefaultAndLegacyToolbars() throws {
        let modes = Set(["dualBrowse", "directoryTree", "list", "icons", "columns"])
        XCTAssertEqual(ToolbarLayout.productDefault.items.compactMap(\.key).filter(modes.contains),
                       ["dualBrowse", "directoryTree", "list", "icons", "columns"])

        let original = ToolbarLayout(style: .labeled, items: [ToolbarItem("copy"), ToolbarItem("list"), ToolbarItem("icons")])
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        legacy.removeValue(forKey: "version")
        let data = try JSONSerialization.data(withJSONObject: legacy)
        var restored = try JSONDecoder().decode(ToolbarLayout.self, from: data)
        XCTAssertEqual(restored.style, original.style)
        XCTAssertEqual(restored.items.compactMap(\.key), ["copy", "dualBrowse", "directoryTree", "list", "icons"])
        restored.items.removeAll { $0.key == "directoryTree" }
        XCTAssertEqual(try JSONDecoder().decode(ToolbarLayout.self, from: JSONEncoder().encode(restored)), restored)
    }

    func testToolbarOverflowsInConfiguredOrderAndReturnsToFullLayout() throws {
        let layout = ToolbarLayout(style: .labeled, items: [
            ToolbarItem("terminal"), ToolbarItem(kind: .separator), ToolbarItem("copyAcross"),
            ToolbarItem(kind: .flexibleSpace), ToolbarItem("rename"), ToolbarItem("tasks")
        ])
        let restored = try JSONDecoder().decode(ToolbarLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(restored, layout)
        let narrow = restored.fitted(to: 345)
        XCTAssertEqual(narrow.visible.compactMap(\.key), ["terminal"])
        XCTAssertEqual(narrow.overflow.compactMap(\.key), ["copyAcross", "rename", "tasks"])
        let wide = restored.fitted(to: 800)
        XCTAssertEqual(wide.visible.compactMap(\.key), ["terminal", "copyAcross", "rename", "tasks"])
        XCTAssertTrue(wide.overflow.isEmpty)
    }

    func testContextLayoutDefaultsKeepObjectsAndSectionsDistinct() {
        XCTAssertEqual(MenuObject.file.defaults.first { $0.id == "path" }?.section, .primary)
        XCTAssertEqual(MenuObject.directory.defaults.first { $0.id == "path" }?.section, .more)
        XCTAssertEqual(MenuObject.column.defaults.first { $0.id == "group.type" }?.section, .primary)
        XCTAssertEqual(MenuObject.column.defaults.first { $0.id == "column.modified" }?.section, .more)
    }

    @MainActor
    func testNativeContextMenuSeparatesGroupsWithoutReordering() {
        let keys = ["open", "preview", "path", "collect"]
        let commands = keys.map { FileCommand(title: $0, icon: "doc", key: $0) {} }
        let menu = commandMenu(commands, more: [], grouped: true)
        XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "|" : $0.title },
                       ["open", "preview", "|", "path", "|", "collect"])
    }

    func testToolbarPreservesAdjacentSpacingAndSeparatorBetweenCommands() {
        let layout = ToolbarLayout(items: [
            ToolbarItem("copy"), ToolbarItem(kind: .separator), ToolbarItem(kind: .flexibleSpace),
            ToolbarItem(kind: .separator), ToolbarItem("rename")
        ])
        XCTAssertEqual(layout.fitted(to: 600).visible.map(\.kind), [.command, .separator, .flexibleSpace, .command])
    }

    @MainActor
    func testActionSearchKeepsCommandsForSelectedFolderAndCurrentDirectory() async throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let folder = try FileOperations.create(in: root, name: "selected", isDirectory: true)
        let browser = Browser()
        browser.openTab(LocationReference(root))
        for _ in 0..<90 where browser.pane.rows.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let entry = try XCTUnwrap(browser.pane.rows.first { $0.name == folder.lastPathComponent })
        browser.pane.selection = [entry.id]
        let actions = browser.searchableActions()
        XCTAssertEqual(actions.first { $0.id == "context.newTab" }?.command.title, "在新标签打开")
        XCTAssertEqual(actions.first { $0.id == "context.terminal" }?.object, entry.url.path)
        XCTAssertEqual(actions.first { $0.id == "newTab" }?.object, root.path)
        XCTAssertEqual(actions.first { $0.command.key == "duplicateTab" }?.object, browser.tab.label)
    }

    @MainActor
    func testCrossPaneCommandsDisableCopyAndMoveForTheSameDirectory() throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try FileEntry(FileOperations.create(in: root, name: "report.txt", isDirectory: false))
        let browser = Browser()
        browser.openTab(LocationReference(root))
        browser.toggleSplit()
        XCTAssertEqual(browser.transferCommand(.copy, pane: browser.pane, entries: [entry]).reason, "来源和目标为同一目录")
        XCTAssertEqual(browser.transferCommand(.move, pane: browser.pane, entries: [entry]).reason, "来源和目标为同一目录")
    }

    @MainActor
    func testToolbarTerminalUsesEachActivePaneAndKeepsItsPreviousSession() throws {
        let manager = FileManager.default
        let left = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: left) }
        let right = try FileOperations.create(in: left, name: "right", isDirectory: true)
        let browser = Browser()
        browser.openTab(LocationReference(left))
        browser.toggleSplit()
        try XCTUnwrap(browser.toolbarCommands()["terminal"]).perform()
        let original = try XCTUnwrap(browser.terminal)
        XCTAssertEqual(original.directory.path, left.path)
        browser.switchPane()
        browser.navigate(LocationReference(right))
        try XCTUnwrap(browser.toolbarCommands()["terminal"]).perform()
        XCTAssertEqual(browser.terminal?.directory.path, right.path)
        XCTAssertEqual(browser.terminalSessions.count, 2)
        browser.switchPane()
        try XCTUnwrap(browser.toolbarCommands()["terminal"]).perform()
        XCTAssertTrue(browser.terminal === original)
    }

    @MainActor
    func testConditionalSelectionCanAppendFilteredOutItemsAndShowEntireDirectory() async throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        for name in ["existing.txt", "match.txt", "other.txt"] {
            _ = try FileOperations.create(in: root, name: name, isDirectory: false)
        }
        let browser = Browser()
        let pane = browser.pane
        pane.navigate(LocationReference(root))
        for _ in 0..<90 where pane.rows.count != 3 { try await Task.sleep(for: .milliseconds(10)) }
        pane.applySearch("existing", scope: .current)
        let current = try XCTUnwrap(pane.rows.first)
        pane.selection = [current.id]
        XCTAssertEqual(pane.conditionCandidates(includeFilteredOut: false).map(\.name), ["existing.txt"])

        let matches = pane.conditionCandidates(includeFilteredOut: true).filter(SelectionCriteria(prefix: "match").matches)
        pane.selectMatching(Set(matches.map(\.id)), append: true, includeFilteredOut: true)
        XCTAssertFalse(pane.hasSearch)
        XCTAssertEqual(Set(pane.rows.map(\.name)), ["existing.txt", "match.txt", "other.txt"])
        XCTAssertEqual(Set(pane.selected.map(\.name)), ["existing.txt", "match.txt"])
    }
}
