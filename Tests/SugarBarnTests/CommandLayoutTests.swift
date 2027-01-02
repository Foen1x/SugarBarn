import AppKit
import XCTest
@testable import FileCore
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

        let expected = ["open", "preview", "copyName", "path", "collect", "rename", "copy", "cut",
                        "copyAcross", "moveAcross", "share", "trash"]
        for (object, entries) in [(MenuObject.file, [first]), (.selection, [first, second])] {
            browser.library.menuLayouts[object] = nil
            let menu = browser.contextMenu(pane: browser.pane, entries: entries)
            XCTAssertEqual(menu.items.compactMap { ($0 as? ActionMenuItem)?.commandKey }, expected)
            XCTAssertEqual(object.defaults.filter { $0.section == .primary && $0.id != "extract" }.map(\.id), expected)
        }

        browser.library.menuLayouts[.directory] = nil
        let directoryOrder = ["open", "newTab", "otherPane", "copyName", "path", "collect", "rename", "copy", "cut",
                              "copyAcross", "moveAcross", "share", "trash"]
        let directoryMenu = browser.contextMenu(pane: browser.pane, entries: [folder])
        XCTAssertEqual(directoryMenu.items.compactMap { ($0 as? ActionMenuItem)?.commandKey }, directoryOrder)
        XCTAssertEqual(MenuObject.directory.defaults.filter { $0.section == .primary }.map(\.id), directoryOrder)

        let oldLayout = [MenuPlacement(id: "copyName", section: .hidden), MenuPlacement(id: "copy", section: .hidden), MenuPlacement(id: "cut", section: .more),
                         MenuPlacement(id: "share", section: .more), MenuPlacement(id: "path", section: .more),
                         MenuPlacement(id: "copyAcross", section: .more), MenuPlacement(id: "moveAcross", section: .hidden),
                         MenuPlacement(id: "extract", section: .more),
                         MenuPlacement(id: "rename", section: .more),
                         MenuPlacement(id: "pin", section: .primary), MenuPlacement(id: "terminal", section: .primary)]
        for object in [MenuObject.file, .directory, .selection, .searchResult] {
            browser.library.menuLayouts[object] = oldLayout
            for key in ["copyName", "copy", "cut", "copyAcross", "moveAcross", "share"] {
                XCTAssertEqual(object.defaults.first { $0.id == key }?.section, .primary)
            }
        }

        for entries in [[first], [folder], [first, second], [archive], [first, archive]] {
            let menu = browser.contextMenu(pane: browser.pane, entries: entries)
            let actions = menu.items.compactMap { $0 as? ActionMenuItem }
            XCTAssertEqual(actions.filter { $0.commandKey == "copyName" }.count, 1)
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

extension CommandLayoutTests {
    func testQuickAccessPreviewDoesNotPersistTemporaryRestoreActions() {
        let transient = "showQuickAccess.recentFiles"
        let old = MenuPlacement(id: "showQuickAccess.previous", section: .more)
        let scene = PreviewMenu(primary: ["open", "addQuickAccess", transient].map {
            MenuPreviewItem(key: $0, count: 1, readOnly: false, split: false, remote: false)
        })
        let stored = MenuObject.location.placements(stored: [old], scene: scene)
        XCTAssertTrue(stored.contains(old))
        XCTAssertFalse(stored.contains { $0.id == transient || $0.id == "addQuickAccess" })
        let preview = scene.arranged(for: .location, configuration: stored, key: { $0.key }, destructive: { $0.destructive })
        XCTAssertEqual(preview.primary.compactMap(\.key), ["open", "addQuickAccess", transient])
    }

    @MainActor
    func testUnsupportedToolbarCommandIsNotConstructed() {
        let layout = ToolbarLayout(items: [.init("diskSurvey"), .init("folder")])
        XCTAssertFalse(ToolbarLayout.catalog.contains("diskSurvey"))
        XCTAssertEqual(layout.commandIDs, ["folder", "text"])
        let browser = Browser()
        XCTAssertNil(browser.toolbarCommands(for: layout)["diskSurvey"])
    }

    func testFitBoundariesAndExpandedMenu() throws {
        for style in ToolbarLayout.Style.allCases {
            var layout = ToolbarLayout.productDefault
            layout.style = style
            layout.items.insert(contentsOf: [.init(kind: .separator), .init(kind: .separator), .init(kind: .flexibleSpace)], at: 1)
            layout.items.append(.init("future"))
            for split in [false, true] {
                let keys = layout.items.compactMap(\.key).filter {
                    $0 != "future" && (split || !["copyAcross", "moveAcross", "compare", "directorySync"].contains($0))
                }
                var previous = 0
                var boundaries = Set([590, 900, 1150])
                for width in 120...3200 {
                    let fit = layout.fitted(to: CGFloat(width), split: split)
                    let visible = fit.visible.compactMap(\.key).count
                    if visible != previous {
                        boundaries.formUnion([width - 1, width, width + 1])
                        XCTAssertGreaterThan(visible, previous)
                    }
                    previous = visible
                }
                for width in boundaries {
                    let fit = layout.fitted(to: CGFloat(width), split: split)
                    XCTAssertEqual((fit.visible + fit.overflow).compactMap(\.key), keys)
                    let cost = fit.visible.reduce(CGFloat(55)) { $0 + layout.width(of: $1, compressed: fit.compressed) + 4 }
                    XCTAssertLessThanOrEqual(cost + (fit.overflow.isEmpty ? 0 : 67), CGFloat(width) + (width < 122 ? 4 : 0))
                    for item in layout.items {
                        if fit.visible.contains(item) { XCTAssertEqual(fit.destination(item), .visible) }
                        if item.key == "future" { XCTAssertEqual(fit.destination(item), .unsupported) }
                        if item.transfer && !split { XCTAssertEqual(fit.destination(item), .splitOnly) }
                    }
                    let expanded = fit.menu.compactMap { entry -> String? in
                        if case .command(let key) = entry { return key }
                        return nil
                    }
                    let expected = fit.overflow.compactMap(\.key).flatMap { key in
                        ToolbarLayoutGroup(rawValue: key)?.keys ?? (key == "folder" ? ["folder", "text"] : [key])
                    }
                    XCTAssertEqual(expanded, expected)
                }
            }
        }
        let one = ToolbarLayout(items: [.init("listLayout")])
        XCTAssertEqual(one.fitted(to: one.minimumWidthForLayoutGroups, split: false).visible, one.items)
        XCTAssertEqual(ToolbarLayout(items: []).minimumWidthForLayoutGroups, 0)
    }

    @MainActor
    func testSceneSnapshotsAgreeWithLocalAndRemoteMenus() throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try ["1.txt","2.txt","3.txt"].map { try FileEntry(FileOperations.create(in: root, name: $0, isDirectory: false)) }
        let folder = try FileEntry(FileOperations.create(in: root, name: "folder", isDirectory: true))
        let browser = Browser()
        browser.openTab(LocationReference(root))
        let pane = browser.pane
        @MainActor func compare(_ object: MenuObject, _ defaults: MenuParts) {
            let scene = MenuScenario(object: object, readOnly: true).parts
            XCTAssertEqual(scene.primary.compactMap(\.key), defaults.primary.compactMap(\.key), object.rawValue)
            XCTAssertEqual(scene.more.compactMap(\.key), defaults.more.compactMap(\.key), object.rawValue)
            XCTAssertEqual(scene.last.compactMap(\.key), defaults.last.compactMap(\.key), object.rawValue)
            let changes: [MenuPlacement] = [.init(id: "missing", section: .primary), .init(id: "copyName", section: .hidden),
                                            .init(id: "open", section: .hidden), .init(id: "open", section: .more),
                                            .init(id: "trash", section: .primary), .init(id: "info", section: .primary)]
            let snapshot = defaults.map(MenuPreviewItem.init)
            for layout in [nil, [], changes] as [[MenuPlacement]?] {
                let preview = snapshot.arranged(for: object, configuration: layout, key: { $0.key }, destructive: { $0.destructive })
                let real = defaults.arranged(for: object, configuration: layout, key: { $0.key }, destructive: { $0.destructive })
                XCTAssertEqual(real.all.map(\.key), preview.all.map(\.key))
                XCTAssertEqual(real.all.map(\.reason), preview.all.map(\.reason))
                XCTAssertEqual(real.last.map(\.key), preview.last.map(\.key))
                XCTAssertEqual(real.more.map(\.key), preview.more.map(\.key))
                XCTAssertEqual(real.primary.map { ContextCommandGroup(key: $0.key) }, preview.primary.map { ContextCommandGroup(key: $0.key) })
            }
        }
        for entries in [[files[0]], [folder], files, []] {
            let (object, parts) = browser.contextCommands(pane: pane, entries: entries)
            compare(object, parts)
        }
        compare(.column, browser.columnMenu(pane))
        pane.applySearch("1", scope: .recursive)
        let (search, searchParts) = browser.contextCommands(pane: pane, entries: [files[0]])
        XCTAssertEqual(search, .searchResult)
        compare(search, searchParts)
        let location = RemoteLocation(mappingID: UUID(), path: try RemotePath("/"))
        for mode in [UInt32(S_IFDIR), UInt32(S_IFREG)] {
            let path = try RemotePath("/item")
            pane.remoteRows = [.init(path: path, attributes: .init(size: nil, permissions: mode, modified: nil))]
            let (object, parts) = browser.remoteContextCommands(pane: pane, location: location, selection: [path])
            compare(object, parts)
            let readOnly = MenuScenario(object: object, readOnly: true).parts
            XCTAssertEqual(readOnly.more.first { $0.key == "rename" }?.reason, "远程映射为只读")
            XCTAssertTrue(object.optionalTools.isEmpty)
        }
    }

    @MainActor
    func testDeveloperToolsOptInAndUseClickedTarget() async throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try FileEntry(FileOperations.create(in: root, name: "a", isDirectory: false))
        let b = try FileEntry(FileOperations.create(in: root, name: "b", isDirectory: false))
        let folder = try FileEntry(FileOperations.create(in: root, name: "folder", isDirectory: true))
        let browser = Browser()
        browser.workspaceID = nil
        let old = browser.library.menuLayouts
        defer { browser.library.menuLayouts = old }
        browser.library.menuLayouts = [:]
        browser.openTab(LocationReference(root))
        let pane = browser.pane
        for _ in 0..<100 where pane.rows.count != 3 { try await Task.sleep(for: .milliseconds(10)) }
        pane.selection = [a.id]
        let (object, defaults) = browser.contextCommands(pane: pane, entries: [b])
        XCTAssertFalse(browser.menuParts(object, defaults: defaults).all.contains { $0.key == "checksum" })
        XCTAssertFalse(ToolbarLayout.productDefault.commandIDs.contains("checksum"))
        let config = object.optionalTools.map { MenuPlacement(id: $0, section: .more) }
        browser.library.menuLayouts[object] = config
        let menu = browser.menuParts(object, defaults: defaults)
        try XCTUnwrap(menu.more.first { $0.key == "checksum" }).perform()
        guard case .checksum(let refs) = browser.developerToolRequest?.tool else { return XCTFail() }
        XCTAssertEqual(refs.first?.location.url.path, b.url.path)
        try XCTUnwrap(menu.more.first { $0.key == "externalDiff" }).perform()
        guard case .diff(let inputs) = browser.developerToolRequest?.tool else { return XCTFail() }
        XCTAssertEqual(inputs.first?.file.location.url.path, b.url.path)
        let bar = browser.toolbarCommands(for: .init(items: [.init("checksum")]))
        try XCTUnwrap(bar["checksum"]).perform()
        guard case .checksum(let current) = browser.developerToolRequest?.tool else { return XCTFail() }
        XCTAssertEqual(current.first?.location.url.path, a.url.path)
        browser.library.menuLayouts[.selection] = config
        let mixed = browser.contextCommands(pane: pane, entries: [a, folder]).1
        XCTAssertNotNil(browser.menuParts(.selection, defaults: mixed).more.first { $0.key == "checksum" }?.reason)
        browser.library.menuLayouts[.background] = config
        let blank = browser.contextCommands(pane: pane, entries: []).1
        try XCTUnwrap(browser.menuParts(.background, defaults: blank).more.first { $0.key == "gitStatus" }).perform()
        guard case .git(let git) = browser.developerToolRequest?.tool else { return XCTFail() }
        XCTAssertEqual(git.location.url.path, root.path)
        browser.library.menuLayouts[.directory] = config
        let tree = browser.directoryNodeCommands(folder.url, in: pane)
        try XCTUnwrap(browser.menuParts(.directory, defaults: tree).more.first { $0.key == "gitStatus" }).perform()
        guard case .git(let target) = browser.developerToolRequest?.tool else { return XCTFail() }
        XCTAssertEqual(target.location.url.path, folder.url.path)
    }
}
