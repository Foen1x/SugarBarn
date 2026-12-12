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
    }

    var style = Style.icons
    var items: [ToolbarItem]

    static let catalog = ["folder", "text", "copy", "cut", "paste", "rename", "preview", "collect", "compress", "extract",
                          "share", "trash", "undo", "copyAcross", "moveAcross", "compare", "directorySync", "split", "list", "icons", "columns",
                          "sort.name", "sort.type", "sort.size", "sort.modified", "sort.location", "hidden", "inspector", "stack", "pairRemote",
                          "terminal", "systemTerminal", "tasks", "refresh", "currentPath", "pin"]

    static let productDefault = ToolbarLayout(items: [
        "folder", "copy", "cut", "paste", "rename", "preview", "collect", "trash", "split", "list", "icons", "columns",
        "refresh", "undo", "terminal", "inspector", "copyAcross", "moveAcross", "compare", "stack", "tasks", "currentPath",
        "hidden", "compress", "extract", "systemTerminal", "share", "text", "sort.name", "sort.type", "sort.size", "sort.modified", "pin"
    ].map(ToolbarItem.init))

    func width(of item: ToolbarItem, compressed: Bool = false) -> CGFloat {
        switch item.kind {
        case .command: item.transfer ? 142 : item.key == "folder" ? (style == .labeled ? 113 : 49) : style == .labeled ? 98 : 32
        case .separator: compressed ? 1 : 11
        case .flexibleSpace: compressed ? 0 : 14
        }
    }

    func fitted(to width: CGFloat) -> (visible: [ToolbarItem], overflow: [ToolbarItem], compressed: Bool) {
        let items = trimmed(items)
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
                                          reason: pane.isHome ? "当前为主页" : nil) { pane.reload() }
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
