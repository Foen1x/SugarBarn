import SwiftUI

struct ToolbarItem: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case command, separator, flexibleSpace }
    var id = UUID()
    let kind: Kind
    let key: String?

    init(_ key: String) {
        kind = .command
        self.key = key
    }

    init(kind: Kind) {
        self.kind = kind
        key = nil
    }

    var transfer: Bool { key == "copyAcross" || key == "moveAcross" }
}

enum ToolbarLayoutGroup: String, CaseIterable {
    case window = "windowLayout", list = "listLayout"

    var title: String { self == .window ? "布局" : "文件" }
    var name: String { self == .window ? "窗口布局" : "列表布局" }
    var keys: [String] {
        switch self {
        case .window: PaneViewMode.allCases.map(\.commandKey)
        case .list: FileListLayout.allCases.map(\.commandKey)
        }
    }

    static let labelWidth: CGFloat = 16
    static let spacing: CGFloat = 2

    func buttonWidth(for key: String, style: ToolbarLayout.Style) -> CGFloat {
        if style == .labeled { return 62 }
        return key == "dualBrowse" ? 52 : 44
    }

    func width(style: ToolbarLayout.Style) -> CGFloat {
        Self.labelWidth + keys.reduce(CGFloat.zero) { $0 + buttonWidth(for: $1, style: style) + Self.spacing }
    }
}

struct ToolbarLayout: Codable, Equatable {
    enum Style: String, Codable, CaseIterable, Identifiable {
        case icons = "仅图标", labeled = "图标与文字"
        var id: Self { self }
        var title: String { self == .icons ? "紧凑" : "宽松" }
    }

    var style = Style.icons
    var items: [ToolbarItem]
    private(set) var version = 3

    // Include collapsed groups and overflow items. The new-folder menu also
    // offers a new text file when that command has no button of its own.
    var commandIDs: Set<String> {
        var keys = Set<String>()
        for item in items {
            guard item.kind == .command, let key = item.key, Self.availableKeys.contains(key) else { continue }
            if let group = ToolbarLayoutGroup(rawValue: key) { keys.formUnion(group.keys) }
            else { keys.insert(key) }
        }
        if keys.contains("folder") { keys.insert("text") }
        return keys
    }

    static let newMenuWidth: CGFloat = 28
    private static let customizeWidth: CGFloat = 55
    private static let overflowWidth: CGFloat = 67
    private static let splitCommands: Set<String> = ["copyAcross", "moveAcross", "compare", "directorySync"]

    static let catalog = ["folder", "text", "copy", "cut", "paste", "rename", "preview", "collect", "compress", "extract",
                          "share", "trash", "undo", "copyAcross", "moveAcross", "compare", "directorySync", "split", "windowLayout", "listLayout",
                          "sort.name", "sort.type", "sort.size", "sort.modified", "sort.location", "hidden", "inspector", "stack", "pairRemote",
                          "terminal", "systemTerminal", "tasks", "refresh", "currentPath", "pin", "gitStatus", "externalDiff", "checksum"]

    static let productDefault: ToolbarLayout = {
        let groups = [
            ["windowLayout"],
            ["listLayout"],
            ["split"],
            ["refresh", "folder"],
            ["cut", "copy", "paste", "undo"],
            ["copyAcross", "moveAcross", "compare", "directorySync"],
            ["collect", "share", "preview", "inspector", "hidden"],
            ["tasks", "terminal"]
        ].map { $0.map(ToolbarItem.init) }
        let items = groups.enumerated().flatMap { index, group in
            index == 0 ? group : [ToolbarItem(kind: .separator)] + group
        }
        return ToolbarLayout(items: items)
    }()

    func width(of item: ToolbarItem, compressed: Bool = false) -> CGFloat {
        switch item.kind {
        case .command:
            if let group = item.key.flatMap(ToolbarLayoutGroup.init(rawValue:)) { return group.width(style: style) }
            if item.transfer { return style == .labeled ? 142 : 60 }
            if item.key == "folder" { return style == .labeled ? 113 : 78 }
            return style == .labeled ? 98 : 48
        case .separator: return compressed ? 1 : 11
        case .flexibleSpace: return compressed ? 0 : 14
        }
    }

    var minimumWidthForLayoutGroups: CGFloat {
        let groups = items.compactMap { $0.key.flatMap(ToolbarLayoutGroup.init(rawValue:)) }
        guard !groups.isEmpty else { return 0 }
        return groups.reduce(CGFloat.zero) { $0 + $1.width(style: style) + 4 }
            + CGFloat(groups.count - 1) * 5 + Self.customizeWidth + Self.overflowWidth
    }

    enum Destination: String {
        case visible = "可见", overflow = "更多", splitOnly = "仅双窗格", merged = "已合并", unsupported = "未知命令"
    }

    struct Fit {
        let visible: [ToolbarItem]
        let overflow: [ToolbarItem]
        let compressed: Bool

        func destination(_ item: ToolbarItem) -> Destination {
            if visible.contains(where: { $0.id == item.id }) { return .visible }
            if overflow.contains(where: { $0.id == item.id }) && item.kind != .flexibleSpace { return .overflow }
            if item.kind != .command { return .merged }
            return ToolbarLayout.splitCommands.contains(item.key ?? "") ? .splitOnly : .unsupported
        }

        enum Entry: Equatable { case heading(String), command(String), separator }

        var menu: [Entry] {
            let hasText = overflow.contains { $0.key == "text" }
            var entries: [Entry] = []
            for item in overflow {
                if let group = item.key.flatMap(ToolbarLayoutGroup.init(rawValue:)) {
                    entries.append(.heading(group.name))
                    entries += group.keys.map(Entry.command)
                } else if let key = item.key {
                    entries.append(.command(key))
                    if key == "folder", !hasText { entries.append(.command("text")) }
                } else if item.kind == .separator { entries.append(.separator) }
            }
            return entries
        }
    }

    private static let availableKeys = Set(catalog)

    func fitted(to width: CGFloat, split: Bool) -> Fit {
        let items = trimmed(items.filter { item in
            guard item.kind == .command else { return true }
            guard let key = item.key, Self.availableKeys.contains(key) else { return false }
            return split || !Self.splitCommands.contains(key)
        })
        let available = max(0, width - Self.customizeWidth)
        func cost(_ items: [ToolbarItem], compressed: Bool) -> CGFloat {
            items.reduce(CGFloat.zero) { $0 + self.width(of: $1, compressed: compressed) + 4 }
        }
        if cost(items, compressed: false) <= available { return Fit(visible: items, overflow: [], compressed: false) }
        if cost(items, compressed: true) <= available { return Fit(visible: items, overflow: [], compressed: true) }

        var visible: [ToolbarItem] = []
        var used: CGFloat = 0
        for item in items {
            used += self.width(of: item, compressed: true) + 4
            if used > max(0, available - Self.overflowWidth) { break }
            visible.append(item)
        }
        return Fit(visible: trimmed(visible), overflow: trimmed(Array(items.dropFirst(visible.count))), compressed: true)
    }

    private func trimmed(_ items: [ToolbarItem]) -> [ToolbarItem] {
        guard let first = items.firstIndex(where: { $0.kind == .command }),
              let last = items.lastIndex(where: { $0.kind == .command }) else { return [] }
        var result: [ToolbarItem] = []
        var separated = false
        for item in items[first...last] {
            if item.kind == .command { separated = false }
            if item.kind == .separator {
                if separated { continue }
                separated = true
            }
            result.append(item)
        }
        return result
    }
}

extension ToolbarLayout {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        style = try container.decode(Style.self, forKey: .style)
        items = try container.decode([ToolbarItem].self, forKey: .items)
        let savedVersion = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        if savedVersion < 3 {
            let oldModes: Set<String> = ["dualBrowse", "directoryTree", "list", "icons", "columns"]
            if let first = items.firstIndex(where: { oldModes.contains($0.key ?? "") }) {
                items = items.enumerated().flatMap { index, item in
                    if index == first {
                        return [ToolbarItem("windowLayout"), ToolbarItem(kind: .separator), ToolbarItem("listLayout")]
                    }
                    return oldModes.contains(item.key ?? "") ? [] : [item]
                }
                items = trimmed(items)
            }
        } else {
            version = savedVersion
        }
        var seen: Set<UUID> = []
        for index in items.indices where !seen.insert(items[index].id).inserted {
            items[index].id = UUID()
        }
    }
}

extension Library {
    func effectiveToolbar(workspaceID: UUID?) -> ToolbarLayout {
        let workspace = namedWorkspaces.first { $0.id == workspaceID }
        return workspace?.toolbarOverride ?? toolbarLayout ?? .productDefault
    }

    func saveToolbar(_ draft: ToolbarLayout?, workspaceID: UUID?) {
        if let workspaceID {
            guard let index = namedWorkspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
            namedWorkspaces[index].toolbarOverride = draft
        } else {
            toolbarLayout = draft
        }
    }
}

extension Browser {
    func browseModeCommand(_ mode: PaneViewMode, key: String) -> FileCommand {
        let pane = pane
        return FileCommand(title: mode.title, icon: toolbarCommandIcon(key),
                           key: key, reason: pane.remoteLocation == nil ? nil : "远程位置使用远程列表",
                           selected: pane.remoteLocation == nil && pane.viewMode == mode) {
            pane.viewMode = mode
            self.focusOrReport(.files)
            self.saveWorkspace()
        }
    }

    func listLayoutCommand(_ layout: FileListLayout) -> FileCommand {
        let pane = pane
        let key = layout.commandKey
        return FileCommand(title: layout.title, icon: toolbarCommandIcon(key),
                           hint: settings.shortcut(for: key).label, key: key,
                           reason: pane.canChooseListLayout ? nil : "当前窗口布局使用固定的文件列表",
                           selected: pane.canChooseListLayout && pane.listLayout == layout) {
            guard pane.canChooseListLayout else { return }
            pane.listLayout = layout
            self.focusOrReport(.files)
            self.saveWorkspace()
        }
    }

    func toolbarCommands(for layout: ToolbarLayout? = nil) -> [String: FileCommand] {
        var commands = currentToolbarCommands(only: layout?.commandIDs)
        // A menu or button may outlive the selection or active pane it displayed.
        for key in commands.keys {
            commands[key]?.perform = { [weak self] in
                self?.performToolbarCommand(key)
            }
        }
        return commands
    }

    func performToolbarCommand(_ key: String) {
        guard let command = currentToolbarCommands(only: [key])[key], command.enabled else { return }
        command.perform()
    }

    private func currentToolbarCommands(only keys: Set<String>?) -> [String: FileCommand] {
        let pane = pane
        let overrides: Set<String> = ["terminal", "refresh", "currentPath", "pin", "gitStatus"]
        let actions = searchableActions(includeContext: false, commandIDs: keys?.subtracting(overrides))
        var commands = Dictionary(uniqueKeysWithValues: actions.map { ($0.id, $0.command) })
        if keys?.contains("gitStatus") != false {
            commands["gitStatus"] = gitStatusCommand(pane: pane, entries: pane.selected)
        }
        if keys?.contains("terminal") != false {
            if let remote = pane.remoteLocation {
                commands["terminal"] = remoteTerminalCommand(at: remote)
            } else {
                let directory = pane.directory
                commands["terminal"] = FileCommand(title: "在当前目录打开终端", icon: "terminal", key: "terminal",
                                                    reason: directory == nil ? "当前无可用目录" : nil,
                                                    detail: directory?.path) {
                    guard let directory else { return }
                    if let session = self.terminalSessions.last(where: { $0.remote == nil && !$0.exited && $0.directory.path == directory.path }) {
                        self.selectTerminal(session)
                    } else {
                        self.showTerminal(at: directory)
                    }
                }
            }
        }
        if keys?.contains("refresh") != false {
            commands["refresh"] = FileCommand(title: "刷新", icon: "arrow.clockwise",
                                              reason: pane.isHome ? "当前为主页" : nil) { pane.refreshContents() }
        }
        if keys?.contains("currentPath") != false {
            commands["currentPath"] = selectedPathsCommand([], directory: pane.directory)
        }
        if keys?.contains("pin") != false {
            commands["pin"] = FileCommand(title: "固定此目录", icon: "pin",
                                         reason: pane.directory.map { directory in
                library.pins.contains { $0.id == directory.path } ? "已固定" : nil
            } ?? (pane.directory == nil ? "当前无可用目录" : nil)) {
                if let directory = pane.directory { self.library.pin(directory) }
            }
        }
        if keys == nil || keys?.contains(where: { $0.hasPrefix("sort.") }) == true {
            for sort in sortCommands(pane) {
                if let key = sort.key, keys?.contains(key) != false { commands[key] = sort }
            }
            if keys?.contains("sort.location") != false, commands["sort.location"] == nil {
                commands["sort.location"] = FileCommand(title: "按所在目录排序", icon: "location",
                                                        reason: "当前列表没有多个来源") {}
            }
        }
        return commands
    }
}

func toolbarCommandName(_ key: String?) -> String {
    switch key {
    case "split": "切换双窗格"
    case "windowLayout": "窗口布局"
    case "listLayout": "列表布局"
    case "dualBrowse": PaneViewMode.dualBrowse.title
    case "directoryTree": PaneViewMode.directoryTree.title
    case "list": "列表（窗口布局）"
    case "detailLayout": "详情"
    case "compactList": "列表（列表布局）"
    case "icons": "图标"
    case "thumbnails": "缩略图"
    case "slideshow": "幻灯片"
    case "columns": "分栏"
    case "undo": "撤销文件操作"
    case "compare": "比较两侧目录"
    case "directorySync": "镜像与双向同步"
    case "stack": "显示暂存区"
    case "terminal": "在当前目录打开终端"
    case "tasks": "任务中心"
    case "currentPath": "复制当前路径"
    case "pin": "固定此目录"
    case "pairRemote": "打开对应目录"
    case let key?: menuCommandName(key)
    case nil: ""
    }
}

func toolbarButtonTitle(_ key: String?, commandTitle: String) -> String {
    switch key {
    case "folder": "新建目录"
    case "text": "新建文件"
    case "preview": "预览"
    case "paste": "粘贴"
    case "hidden": "隐藏项"
    case "rename": "重命名"
    case "trash": "废纸篓"
    case "undo": "撤销"
    case "split": "双窗格"
    case "list", "compactList": "列表"
    case "icons": "图标"
    case "columns": "分栏"
    case "inspector": "信息"
    case "collect": "暂存"
    case "compress": commandTitle
    case "stack": "暂存区"
    case "copyAcross", "moveAcross": commandTitle.components(separatedBy: " · ").first ?? commandTitle
    case "tasks": "任务"
    case "systemTerminal": "系统终端"
    case "terminal": "终端"
    case "currentPath": "复制地址"
    case "pin": "固定目录"
    case "compare": "比较目录"
    case "directorySync": "目录同步"
    case "sort.name": "按名称"
    case "sort.type": "按类型"
    case "sort.size": "按大小"
    case "sort.modified": "按时间"
    case "sort.location": "按位置"
    default: commandTitle.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
    }
}

func toolbarCommandIcon(_ key: String?) -> String {
    switch key {
    case "gitStatus": "point.3.connected.trianglepath.dotted"
    case "externalDiff": "arrow.left.arrow.right"
    case "checksum": "number"
    case "folder": "folder.badge.plus"
    case "text": "doc.badge.plus"
    case "copy", "copyAcross": "document.on.document"
    case "cut": "scissors"
    case "paste": "clipboard"
    case "rename": "pencil"
    case "preview", "hidden": "eye"
    case "collect": "tray.and.arrow.down"
    case "compress": "archivebox"
    case "extract": "folder.badge.plus"
    case "share": "square.and.arrow.up"
    case "trash": "trash"
    case "undo": "arrow.uturn.backward"
    case "moveAcross": "arrow.right"
    case "compare", "split": "rectangle.split.2x1"
    case "directorySync": "arrow.triangle.2.circlepath"
    case "windowLayout": "rectangle.split.2x1"
    case "listLayout": "list.bullet.rectangle"
    case "dualBrowse": "sidebar.left"
    case "directoryTree": "list.bullet.indent"
    case "list": "rectangle"
    case "detailLayout": "list.bullet.rectangle"
    case "compactList": "list.bullet"
    case "icons": "square.grid.2x2"
    case "thumbnails": "photo.on.rectangle"
    case "slideshow": "rectangle.righthalf.inset.filled"
    case "columns": "rectangle.split.3x1"
    case "inspector": "sidebar.right"
    case "stack": "tray.full"
    case "terminal", "systemTerminal": "terminal"
    case "tasks": "list.bullet.rectangle"
    case "refresh": "arrow.clockwise"
    case "currentPath": "link"
    case "pin": "pin"
    case "pairRemote": "rectangle.split.2x1"
    default: "arrow.up.arrow.down"
    }
}
