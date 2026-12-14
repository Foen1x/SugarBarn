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

struct ToolbarLayout: Codable, Equatable {
    enum Style: String, Codable, CaseIterable, Identifiable {
        case icons = "仅图标", labeled = "图标与文字"
        var id: Self { self }
        var title: String { self == .icons ? "紧凑" : "宽松" }
    }

    var style = Style.icons
    var items: [ToolbarItem]
    private(set) var version = 2

    static let newMenuWidth: CGFloat = 28
    private static let splitCommands: Set<String> = ["copyAcross", "moveAcross", "compare", "directorySync"]

    static let catalog = ["folder", "text", "copy", "cut", "paste", "rename", "preview", "collect", "compress", "extract",
                          "share", "trash", "undo", "copyAcross", "moveAcross", "compare", "directorySync", "split", "dualBrowse", "directoryTree", "list", "icons", "columns",
                          "sort.name", "sort.type", "sort.size", "sort.modified", "sort.location", "hidden", "inspector", "stack", "pairRemote",
                          "terminal", "systemTerminal", "tasks", "refresh", "currentPath", "pin"]

    static let productDefault: ToolbarLayout = {
        let groups = [
            ["dualBrowse", "directoryTree", "list", "icons", "columns"],
            ["split"],
            ["refresh", "folder"],
            ["cut", "copy", "paste", "undo"],
            ["copyAcross", "moveAcross", "compare", "directorySync"],
            ["collect", "share", "preview", "inspector", "hidden"],
            ["tasks", "terminal"]
        ].map { $0.map(ToolbarItem.init) }
        let items = groups.joined(separator: [ToolbarItem(kind: .separator)])
        return ToolbarLayout(items: Array(items))
    }()

    func width(of item: ToolbarItem, compressed: Bool = false) -> CGFloat {
        switch item.kind {
        case .command:
            if item.transfer { return style == .labeled ? 142 : 60 }
            if item.key == "folder" { return style == .labeled ? 113 : 78 }
            return style == .labeled ? 98 : 48
        case .separator: return compressed ? 1 : 11
        case .flexibleSpace: return compressed ? 0 : 14
        }
    }

    func fitted(to width: CGFloat, split: Bool) -> (visible: [ToolbarItem], overflow: [ToolbarItem], compressed: Bool) {
        let items = trimmed(split ? items : items.filter { !Self.splitCommands.contains($0.key ?? "") })
        let available = max(0, width - 55)
        func cost(_ items: [ToolbarItem], compressed: Bool) -> CGFloat {
            items.reduce(CGFloat.zero) { $0 + self.width(of: $1, compressed: compressed) + 4 }
        }
        if cost(items, compressed: false) <= available { return (items, [], false) }
        if cost(items, compressed: true) <= available { return (items, [], true) }

        var visible: [ToolbarItem] = []
        var used: CGFloat = 0
        for item in items {
            used += self.width(of: item, compressed: true) + 4
            if used > max(0, available - 67) { break }
            visible.append(item)
        }
        return (trimmed(visible), trimmed(Array(items.dropFirst(visible.count))), true)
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
        if savedVersion >= 2 {
            version = savedVersion
        } else if let old = items.firstIndex(where: { $0.key == "directoryTree" }) {
            items.insert(ToolbarItem("dualBrowse"), at: old)
        } else if savedVersion == 0, let details = items.firstIndex(where: { $0.key == "list" }) {
            items.insert(contentsOf: [ToolbarItem("dualBrowse"), ToolbarItem("directoryTree")], at: details)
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

    func toolbarCommands() -> [String: FileCommand] {
        let pane = pane
        var commands = Dictionary(uniqueKeysWithValues: searchableActions(includeContext: false).map { ($0.id, $0.command) })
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
        commands["refresh"] = FileCommand(title: "刷新", icon: "arrow.clockwise",
                                          reason: pane.isHome ? "当前为主页" : nil) { pane.refreshContents() }
        commands["currentPath"] = selectedPathsCommand([], directory: pane.directory)
        commands["pin"] = FileCommand(title: "固定此目录", icon: "pin",
                                     reason: pane.directory.map { directory in
            library.pins.contains { $0.id == directory.path } ? "已固定" : nil
        } ?? (pane.directory == nil ? "当前无可用目录" : nil)) {
            if let directory = pane.directory { self.library.pin(directory) }
        }
        for sort in sortCommands(pane) {
            if let key = sort.key { commands[key] = sort }
        }
        if commands["sort.location"] == nil {
            commands["sort.location"] = FileCommand(title: "按所在目录排序", icon: "location",
                                                    reason: "当前列表没有多个来源") {}
        }
        return commands
    }
}

func toolbarCommandName(_ key: String?) -> String {
    switch key {
    case "split": "切换双窗格"
    case "dualBrowse": PaneViewMode.dualBrowse.title
    case "directoryTree": PaneViewMode.directoryTree.title
    case "list": "详情列表"
    case "icons": "图标视图"
    case "columns": "分栏视图"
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
    case "list": "详情"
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
    case "dualBrowse": "sidebar.left"
    case "directoryTree": "list.bullet.indent"
    case "list": "list.bullet"
    case "icons": "square.grid.2x2"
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
