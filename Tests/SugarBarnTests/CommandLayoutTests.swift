import AppKit
import XCTest
import FileCore
@testable import SugarBarn

final class CommandLayoutTests: XCTestCase {
    func testDefaultToolbarGroupsAndLegacyMigration() throws {
        let defaults = ToolbarLayout.productDefault.items
        XCTAssertEqual(defaults.compactMap(\.key).prefix(2), ["windowLayout", "listLayout"])
        XCTAssertEqual(Set(defaults.map(\.id)).count, defaults.count)
        XCTAssertEqual(ToolbarLayoutGroup.window.title, "布局")
        XCTAssertEqual(ToolbarLayoutGroup.list.title, "文件")
        XCTAssertEqual(toolbarButtonTitle("compactList", commandTitle: "列表（列表布局）"), "列表")
        XCTAssertEqual(ToolbarLayoutGroup.window.keys, ["dualBrowse", "list", "directoryTree", "columns"])
        XCTAssertEqual(ToolbarLayoutGroup.list.keys, ["detailLayout", "compactList", "icons", "thumbnails", "slideshow"])
        let original = ToolbarLayout(style: .labeled, items: [
            ToolbarItem("copy"), ToolbarItem("list"), ToolbarItem("icons"), ToolbarItem("terminal")
        ])
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        for version in [nil, 2] as [Int?] {
            var legacy = encoded
            legacy["version"] = version
            let data = try JSONSerialization.data(withJSONObject: legacy)
            var restored = try JSONDecoder().decode(ToolbarLayout.self, from: data)
            XCTAssertEqual(restored.style, original.style)
            XCTAssertEqual(restored.items.compactMap(\.key), ["copy", "windowLayout", "listLayout", "terminal"])
            restored.items.removeAll { $0.key == "windowLayout" }
            XCTAssertEqual(try JSONDecoder().decode(ToolbarLayout.self, from: JSONEncoder().encode(restored)), restored)
        }
    }

    func testSavedToolbarRepairsRepeatedSeparatorIDsWithoutMovingItems() throws {
        let separator = ToolbarItem(kind: .separator)
        let original = ToolbarLayout(items: [ToolbarItem("copy"), separator, ToolbarItem("cut"), separator, ToolbarItem("paste")])
        let restored = try JSONDecoder().decode(ToolbarLayout.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(restored.items.map(\.key), original.items.map(\.key))
        XCTAssertEqual(restored.items.map(\.kind), original.items.map(\.kind))
        XCTAssertEqual(restored.items[1].id, separator.id)
        XCTAssertEqual(Set(restored.items.map(\.id)).count, restored.items.count)
        XCTAssertEqual(try JSONDecoder().decode(ToolbarLayout.self, from: JSONEncoder().encode(restored)), restored)
    }

    func testToolbarOverflowsInConfiguredOrderAndReturnsToFullLayout() throws {
        let layout = ToolbarLayout(style: .labeled, items: [
            ToolbarItem("terminal"), ToolbarItem(kind: .separator), ToolbarItem("copyAcross"),
            ToolbarItem(kind: .flexibleSpace), ToolbarItem("rename"), ToolbarItem("tasks")
        ])
        let restored = try JSONDecoder().decode(ToolbarLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(restored, layout)
        let narrow = restored.fitted(to: 345, split: true)
        XCTAssertEqual(narrow.visible.compactMap(\.key), ["terminal"])
        XCTAssertEqual(narrow.overflow.compactMap(\.key), ["copyAcross", "rename", "tasks"])
        let wide = restored.fitted(to: 800, split: true)
        XCTAssertEqual(wide.visible.compactMap(\.key), ["terminal", "copyAcross", "rename", "tasks"])
        XCTAssertTrue(wide.overflow.isEmpty)
        let single = restored.fitted(to: 345, split: false)
        XCTAssertEqual((single.visible + single.overflow).compactMap(\.key), ["terminal", "rename", "tasks"])
    }

    func testDefaultToolbarOrderWithAndWithoutSplitPanes() {
        let defaults = ToolbarLayout.productDefault
        let beforeSplit = ["windowLayout", "listLayout", "split",
                           "refresh", "folder", "cut", "copy", "paste", "undo"]
        let afterSplit = ["collect", "share", "preview", "inspector", "hidden", "tasks", "terminal"]
        let splitCommands = ["copyAcross", "moveAcross", "compare", "directorySync"]
        let single = defaults.fitted(to: 1550, split: false)
        XCTAssertEqual(single.visible.compactMap(\.key), beforeSplit + afterSplit)
        let beforeSplitButton = zip(single.visible, single.visible.dropFirst()).first { $0.1.key == "split" }?.0
        XCTAssertEqual(beforeSplitButton?.kind, .separator)
        XCTAssertTrue(single.overflow.isEmpty)
        let dual = defaults.fitted(to: 1550, split: true)
        XCTAssertEqual(dual.visible.compactMap(\.key), beforeSplit + splitCommands + afterSplit)
        XCTAssertTrue(dual.overflow.isEmpty)
        let minimum = defaults.fitted(to: defaults.minimumWidthForLayoutGroups, split: false)
        XCTAssertEqual(minimum.visible.compactMap(\.key).prefix(2), ["windowLayout", "listLayout"])
        let narrow = defaults.fitted(to: 300, split: false)
        XCTAssertEqual((narrow.visible + narrow.overflow).compactMap(\.key), beforeSplit + afterSplit)
        XCTAssertEqual(toolbarCommandName("dualBrowse"), "目录浏览")
        XCTAssertEqual(toolbarButtonTitle("compress", commandTitle: toolbarCommandName("compress")), "压缩…")
    }

    func testContextLayoutDefaultsKeepObjectsAndSectionsDistinct() {
        for object in [MenuObject.file, .directory, .selection, .searchResult, .location] {
            XCTAssertEqual(object.defaults.first { $0.id == "finderInfo" }?.section, .more)
        }
        XCTAssertEqual(MenuObject.file.defaults.first { $0.id == "path" }?.section, .primary)
        XCTAssertEqual(MenuObject.directory.defaults.first { $0.id == "path" }?.section, .primary)
        XCTAssertEqual(MenuObject.directory.defaults.first { $0.id == "collect" }?.section, .primary)
        XCTAssertEqual(MenuObject.directory.defaults.first { $0.id == "rename" }?.section, .primary)
        XCTAssertEqual(MenuObject.searchResult.defaults.first { $0.id == "rename" }?.section, .primary)
        XCTAssertEqual(MenuObject.column.defaults.first { $0.id == "group.type" }?.section, .primary)
        XCTAssertEqual(MenuObject.column.defaults.first { $0.id == "column.modified" }?.section, .more)
    }

    func testContextMenuStaysInsideVisibleDisplayAtBothVerticalEdges() {
        let display = NSRect(x: -1200, y: 40, width: 1200, height: 700)
        let size = NSSize(width: 240, height: 330)
        XCTAssertEqual(contextMenuOrigin(at: NSPoint(x: -600, y: 450), size: size, visibleFrame: display),
                       NSPoint(x: -600, y: 450))
        XCTAssertEqual(contextMenuOrigin(at: NSPoint(x: -40, y: 45), size: size, visibleFrame: display),
                       NSPoint(x: -240, y: 375))
        XCTAssertEqual(contextMenuOrigin(at: NSPoint(x: -580, y: 200), size: size, visibleFrame: display),
                       NSPoint(x: -580, y: 530))
        XCTAssertEqual(contextMenuOrigin(at: NSPoint(x: -600, y: 370), size: size, visibleFrame: display),
                       NSPoint(x: -600, y: 370))
        XCTAssertEqual(contextMenuOrigin(at: NSPoint(x: -600, y: 738), size: size, visibleFrame: display),
                       NSPoint(x: -600, y: 738))
        XCTAssertEqual(contextMenuOrigin(at: NSPoint(x: -600, y: 340),
                                         size: NSSize(width: 1500, height: 740), visibleFrame: display),
                       NSPoint(x: -1200, y: 740))
    }

    @MainActor
    func testNativeContextMenuSeparatesGroupsWithoutReordering() {
        let keys = ["open", "preview", "path", "collect"]
        let commands = keys.map { FileCommand(title: $0, icon: "doc", key: $0) {} }
        let menu = commandMenu(commands, more: [], grouped: true)
        XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "|" : $0.title },
                       ["open", "preview", "|", "path", "|", "collect"])
    }

    @MainActor
    func testFileMenusAlignDefaultOrderAndKeepRequiredActionsAtFirstLevel() throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try FileEntry(FileOperations.create(in: root, name: "first.txt", isDirectory: false))
        let second = try FileEntry(FileOperations.create(in: root, name: "second.txt", isDirectory: false))
        let folder = try FileEntry(FileOperations.create(in: root, name: "folder", isDirectory: true))
        let archive = try FileEntry(FileOperations.create(in: root, name: "example.ZIP", isDirectory: false))
        let browser = Browser()
        browser.workspaceID = nil
        let originalLayouts = browser.library.menuLayouts
        defer { browser.library.menuLayouts = originalLayouts }

        let expected = ["open", "preview", "path", "collect", "rename", "copy", "cut",
                        "copyAcross", "moveAcross", "share", "trash"]
        for (object, entries) in [(MenuObject.file, [first]), (.selection, [first, second])] {
            browser.library.menuLayouts[object] = nil
            let menu = browser.contextMenu(pane: browser.pane, entries: entries)
            XCTAssertEqual(menu.items.compactMap { ($0 as? ActionMenuItem)?.commandKey }, expected)
            XCTAssertEqual(object.defaults.filter { $0.section == .primary && $0.id != "extract" }.map(\.id), expected)
        }

        browser.library.menuLayouts[.directory] = nil
        let directoryOrder = ["open", "newTab", "otherPane", "path", "collect", "rename", "copy", "cut",
                              "copyAcross", "moveAcross", "share", "trash"]
        let directoryMenu = browser.contextMenu(pane: browser.pane, entries: [folder])
        XCTAssertEqual(directoryMenu.items.compactMap { ($0 as? ActionMenuItem)?.commandKey }, directoryOrder)
        XCTAssertEqual(MenuObject.directory.defaults.filter { $0.section == .primary }.map(\.id), directoryOrder)

        let oldLayout = [MenuPlacement(id: "copy", section: .hidden), MenuPlacement(id: "cut", section: .more),
                         MenuPlacement(id: "share", section: .more), MenuPlacement(id: "path", section: .more),
                         MenuPlacement(id: "copyAcross", section: .more), MenuPlacement(id: "moveAcross", section: .hidden),
                         MenuPlacement(id: "extract", section: .more),
                         MenuPlacement(id: "rename", section: .more),
                         MenuPlacement(id: "pin", section: .primary), MenuPlacement(id: "terminal", section: .primary)]
        for object in [MenuObject.file, .directory, .selection, .searchResult] {
            browser.library.menuLayouts[object] = oldLayout
            for key in ["copy", "cut", "copyAcross", "moveAcross", "share"] {
                XCTAssertEqual(object.defaults.first { $0.id == key }?.section, .primary)
            }
        }

        for entries in [[first], [folder], [first, second], [archive], [first, archive]] {
            let menu = browser.contextMenu(pane: browser.pane, entries: entries)
            let actions = menu.items.compactMap { $0 as? ActionMenuItem }
            let copy = try XCTUnwrap(actions.first { $0.commandKey == "copy" })
            let cut = try XCTUnwrap(actions.first { $0.commandKey == "cut" })
            XCTAssertTrue(copy.title.hasPrefix("复制 \(entries.count) 项"))
            XCTAssertTrue(copy.isEnabled)
            XCTAssertNotNil(copy.image)
            XCTAssertNotNil(cut.image)
            XCTAssertTrue(actions.contains { $0.commandKey == "share" })
            XCTAssertTrue(actions.contains { $0.commandKey == "copyAcross" })
            XCTAssertTrue(actions.contains { $0.commandKey == "moveAcross" })
            XCTAssertEqual(actions.first { $0.commandKey == "extract" }?.isEnabled, entries == [archive] ? true : nil)
            XCTAssertEqual(menu.items.last?.title, "更多")
            XCTAssertTrue(actions.contains { $0.commandKey == "trash" })
            let more = try XCTUnwrap(menu.items.last?.submenu)
            XCTAssertEqual(more.items.last?.title, "自定义此菜单…")
            let moreKeys = more.items.compactMap { ($0 as? ActionMenuItem)?.commandKey }
            XCTAssertFalse(actions.contains { $0.commandKey == "finderInfo" })
            let finderInfo = try XCTUnwrap(more.items.first { ($0 as? ActionMenuItem)?.commandKey == "finderInfo" })
            XCTAssertEqual(finderInfo.title, "显示简介")
            XCTAssertTrue(finderInfo.isEnabled)
            XCTAssertNotNil(finderInfo.image)
            let openKeys = ["openWith", "defaultOpenWith"]
            XCTAssertFalse(actions.contains { openKeys.contains($0.commandKey ?? "") })
            let openActions = more.items.compactMap { $0 as? ActionMenuItem }.filter { openKeys.contains($0.commandKey ?? "") }
            if entries.count == 1 && !entries[0].browsable {
                XCTAssertEqual(openActions.map(\.title), ["选择本次打开方式…", "选择类型打开方式…"])
                for (index, action) in openActions.enumerated() {
                    XCTAssertTrue(action.performShortcut())
                    XCTAssertEqual(browser.openApplicationRequest?.entry.id, entries[0].id)
                    XCTAssertEqual(browser.openApplicationRequest?.setsDefault, index == 1)
                    browser.openApplicationRequest = nil
                }
            } else {
                XCTAssertTrue(openActions.isEmpty)
            }
            XCTAssertTrue(moreKeys.filter { ["copyAcross", "moveAcross", "extract"].contains($0) }.isEmpty)
            XCTAssertEqual(moreKeys.contains("path"), entries != [folder])
            if entries == [folder] {
                XCTAssertTrue(actions.contains { $0.commandKey == "path" })
                XCTAssertTrue(actions.contains { $0.commandKey == "collect" })
                let rename = try XCTUnwrap(actions.first { $0.commandKey == "rename" })
                XCTAssertTrue(rename.isEnabled)
                XCTAssertNotNil(rename.image)
                XCTAssertFalse(moreKeys.contains("rename"))
            }
            XCTAssertTrue(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.image != nil })
            XCTAssertTrue(more.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.image != nil })
            XCTAssertFalse(actions.contains { $0.commandKey == "pin" })
            XCTAssertEqual(moreKeys.contains("pin"), entries == [folder])
            XCTAssertFalse(actions.contains { $0.commandKey == "terminal" })
            XCTAssertEqual(moreKeys.contains("terminal"), entries == [folder])
        }

        let treeMenu = browser.configuredMenu(.directory, defaults: browser.directoryNodeCommands(folder.url, in: browser.pane))
        let treeMore = try XCTUnwrap(treeMenu.items.last?.submenu)
        XCTAssertTrue(treeMenu.items.contains { ($0 as? ActionMenuItem)?.commandKey == "path" })
        XCTAssertTrue(treeMenu.items.contains { ($0 as? ActionMenuItem)?.commandKey == "collect" })
        XCTAssertTrue(treeMenu.items.contains { ($0 as? ActionMenuItem)?.commandKey == "rename" && $0.isEnabled })
        XCTAssertFalse(treeMore.items.contains { ($0 as? ActionMenuItem)?.commandKey == "rename" })
        XCTAssertEqual(treeMore.items.last?.title, "自定义此菜单…")
        XCTAssertTrue(treeMore.items.contains { ($0 as? ActionMenuItem)?.commandKey == "pin" })
        XCTAssertTrue(treeMore.items.contains { ($0 as? ActionMenuItem)?.commandKey == "terminal" })
        XCTAssertTrue(treeMore.items.contains { ($0 as? ActionMenuItem)?.commandKey == "finderInfo" && $0.isEnabled })

        let background = browser.contextMenu(pane: browser.pane, entries: [])
        let breadcrumb = browser.configuredMenu(.breadcrumb, defaults: browser.breadcrumbMenu(root))
        for menu in [background, breadcrumb] {
            XCTAssertFalse(menu.items.contains { ($0 as? ActionMenuItem)?.commandKey == "terminal" })
            let more = try XCTUnwrap(menu.items.last?.submenu)
            XCTAssertTrue(more.items.contains { ($0 as? ActionMenuItem)?.commandKey == "terminal" })
        }

        let emptyMenu = browser.configuredMenu(.background, defaults: MenuParts(primary: []))
        XCTAssertEqual(emptyMenu.items.map(\.title), ["更多"])
        XCTAssertEqual(emptyMenu.items.first?.submenu?.items.map(\.title), ["自定义此菜单…"])
    }

    func testToolbarPreservesAdjacentSpacingAndSeparatorBetweenCommands() {
        let layout = ToolbarLayout(items: [
            ToolbarItem("copy"), ToolbarItem(kind: .separator), ToolbarItem(kind: .flexibleSpace),
            ToolbarItem(kind: .separator), ToolbarItem("rename")
        ])
        XCTAssertEqual(layout.fitted(to: 600, split: false).visible.map(\.kind), [.command, .separator, .flexibleSpace, .command])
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
