import AppKit
import FileCore
import SwiftUI

struct ShortcutBinding: Equatable, Codable, Hashable {
    private static let flags: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
    static let specialKeys: [UInt16: String] = [
        36: "return", 76: "return", 48: "tab", 49: "space", 51: "delete", 53: "escape",
        117: "forwarddelete", 123: "left", 124: "right", 125: "down", 126: "up",
        122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7",
        100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12"
    ]
    let key: String
    let modifiers: UInt

    static let unassigned = Self("")

    init(_ key: String, _ modifiers: NSEvent.ModifierFlags = []) {
        self.key = key.lowercased()
        self.modifiers = modifiers.intersection(Self.flags).rawValue
    }

    init?(event: NSEvent) {
        guard let key = Self.specialKeys[event.keyCode] ?? event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers,
              key.count == 1 || Self.specialKeys[event.keyCode] != nil else { return nil }
        self.init(key, event.modifierFlags)
    }

    init(press: KeyPress) {
        let character = press.key.character
        let string = String(character)
        let special = ["\r": "return", "\t": "tab", " ": "space", "\u{1b}": "escape", "\u{7f}": "delete",
                       "\u{f700}": "up", "\u{f701}": "down", "\u{f702}": "left", "\u{f703}": "right",
                       "\u{f728}": "forwarddelete"]
        let scalar = character.unicodeScalars.first?.value ?? 0
        let key = (0xf704...0xf70f).contains(scalar) ? "f\(scalar - 0xf703)" : special[string] ?? string
        let flags: [(EventModifiers, NSEvent.ModifierFlags)] = [(.command, .command), (.control, .control), (.shift, .shift), (.option, .option)]
        self.init(key, flags.reduce(into: NSEvent.ModifierFlags()) { result, pair in
            if press.modifiers.contains(pair.0) { result.insert(pair.1) }
        })
    }

    var label: String {
        guard !key.isEmpty else { return "" }
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        let symbols: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let keys = ["return": "↩", "tab": "⇥", "space": "空格", "delete": "⌫", "forwarddelete": "⌦",
                    "escape": "Esc", "left": "←", "right": "→", "down": "↓", "up": "↑"]
        return symbols.filter { flags.contains($0.0) }.map(\.1).joined() + (keys[key] ?? key.uppercased())
    }

    var isAssignable: Bool { modifiers != 0 || Self.specialKeys.values.contains(key) }
}

struct ShortcutAction: Identifiable {
    let id: String
    let title: String
    let group: String
    var filesOnly = false
}

enum SettingsShortcut: String, CaseIterable {
    case chooseStartupFolder = "chooseStartupFolder"
    case chooseNewTabFolder = "chooseNewTabFolder"
    case editContextMenus = "editContextMenus"
    case editSettingsToolbar = "editSettingsToolbar"
    case showSSHConnections = "showSSHConnections"
    case showRemoteMappings = "showRemoteMappings"
    case addSSHConnection = "addSSHConnection"
    case removeSSHConnection = "removeSSHConnection"
    case chooseSSHKey = "chooseSSHKey"
    case testSSHConnection = "testSSHConnection"
    case stopSSHTest = "stopSSHTest"
    case reviewSSHHostKey = "reviewSSHHostKey"
    case confirmSSHHostKey = "confirmSSHHostKey"
    case saveSSHConnection = "saveSSHConnection"
    case addRemoteMapping = "addRemoteMapping"
    case removeRemoteMapping = "removeRemoteMapping"
    case fillRemoteAddress = "fillRemoteAddress"
    case browseRemoteFolder = "browseRemoteFolder"
    case choosePairedFolder = "choosePairedFolder"
    case clearPairedFolder = "clearPairedFolder"
    case duplicateRemoteMapping = "duplicateRemoteMapping"
    case testRemoteMapping = "testRemoteMapping"
    case saveRemoteMapping = "saveRemoteMapping"
    case chooseMountPoint = "chooseMountPoint"
    case resetMountPoint = "resetMountPoint"
    case mountRemoteVolume = "mountRemoteVolume"
    case openRemoteVolume = "openRemoteVolume"
    case ejectRemoteVolume = "ejectRemoteVolume"
    case refreshMountProvider = "refreshMountProvider"
    case testProxy = "testProxy"
    case saveProxy = "saveProxy"
    case browseFileIconThemes = "browseFileIconThemes"
    case importFileIconTheme = "importFileIconTheme"
    case updateFileIconTheme = "updateFileIconTheme"
    case removeFileIconTheme = "removeFileIconTheme"

    var id: String { "settings." + rawValue }

    var title: String {
        switch self {
        case .chooseStartupFolder: "选择启动目录"
        case .chooseNewTabFolder: "选择新标签默认目录"
        case .editContextMenus: "自定右键菜单"
        case .editSettingsToolbar: "自定工具栏"
        case .showSSHConnections: "切换到 SSH 连接"
        case .showRemoteMappings: "切换到目录映射"
        case .addSSHConnection: "新建 SSH 连接"
        case .removeSSHConnection: "移除 SSH 连接"
        case .chooseSSHKey: "选择 SSH 私钥"
        case .testSSHConnection: "测试 SSH 连接"
        case .stopSSHTest: "停止 SSH 测试"
        case .reviewSSHHostKey: "核对 SSH 主机指纹"
        case .confirmSSHHostKey: "确认 SSH 主机指纹"
        case .saveSSHConnection: "保存 SSH 连接"
        case .addRemoteMapping: "新建目录映射"
        case .removeRemoteMapping: "移除目录映射"
        case .fillRemoteAddress: "填入远程地址"
        case .browseRemoteFolder: "浏览服务器目录"
        case .choosePairedFolder: "选择本机配对目录"
        case .clearPairedFolder: "清除本机配对"
        case .duplicateRemoteMapping: "复制目录映射"
        case .testRemoteMapping: "测试目录映射"
        case .saveRemoteMapping: "保存目录映射"
        case .chooseMountPoint: "选择挂载点"
        case .resetMountPoint: "使用默认挂载点"
        case .mountRemoteVolume: "挂载远程卷"
        case .openRemoteVolume: "在访达中打开远程卷"
        case .ejectRemoteVolume: "推出远程卷"
        case .refreshMountProvider: "重新检查挂载组件"
        case .testProxy: "测试代理连接"
        case .saveProxy: "保存代理设置"
        case .browseFileIconThemes: "获取更多文件图标主题"
        case .importFileIconTheme: "从 GitHub 导入图标主题"
        case .updateFileIconTheme: "检查图标主题更新"
        case .removeFileIconTheme: "移除图标主题"
        }
    }
}

extension View {
    @MainActor
    func settingsShortcut(_ action: SettingsShortcut) -> some View {
        keyboardShortcut(Library.shared.settings.shortcut(for: action.id).keyboardShortcut)
    }
}

extension ShortcutBinding {
    var keyboardShortcut: KeyboardShortcut? {
        let special: [String: KeyEquivalent] = [
            "return": .return, "tab": .tab, "space": .space, "escape": .escape, "delete": .delete,
            "forwarddelete": .deleteForward, "up": .upArrow, "down": .downArrow, "left": .leftArrow, "right": .rightArrow
        ]
        let equivalent: KeyEquivalent
        if let specialKey = special[key] {
            equivalent = specialKey
        } else if key.hasPrefix("f"), let number = Int(key.dropFirst()), (1...12).contains(number),
                  let scalar = UnicodeScalar(0xf703 + number) {
            equivalent = KeyEquivalent(Character(scalar))
        } else if key.count == 1, let character = key.first {
            equivalent = KeyEquivalent(character)
        } else {
            return nil
        }
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        var result: EventModifiers = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.shift) { result.insert(.shift) }
        return KeyboardShortcut(equivalent, modifiers: result)
    }
}

extension Preferences {
    func shortcut(for id: String) -> ShortcutBinding {
        shortcuts?[id] ?? defaultShortcuts(for: id).first ?? .unassigned
    }

    func defaultShortcuts(for id: String) -> [ShortcutBinding] {
        let editing: NSEvent.ModifierFlags = keys == .mac ? .command : .control
        switch id {
        case "undo": return [.init("z", [.command, .option]), .init("z", editing)]
        case "selectAll": return [.init("a", editing)]
        case "copy": return [.init("c", editing)]
        case "cut": return [.init("x", editing)]
        case "paste": return [.init("v", editing)]
        case "address": return [.init("l", editing)]
        case "open": return keys == .mac ? [.init("down", .command)] : [.init("return"), .init("down", .command)]
        case "rename": return [.init(keys == .mac ? "return" : "f2")]
        case "preview": return [.init("space")]
        case "trash": return keys == .mac ? [.init("delete", .command)] : [.init("forwarddelete"), .init("delete", .command)]
        case "terminal": return [.init(terminalShortcut.key, terminalShortcut.modifiers)]
        case "actionSearch":
            switch actionSearchShortcut ?? .commandShiftP {
            case .commandShiftP: return [.init("p", [.command, .shift])]
            case .commandOptionP: return [.init("p", [.command, .option])]
            case .controlOptionP: return [.init("p", [.control, .option])]
            }
        default:
            return Self.standardShortcuts[id].map { [$0] } ?? []
        }
    }

    func matchesShortcut(_ key: ShortcutBinding, action id: String) -> Bool {
        shortcutBindings(for: id).contains(key)
    }

    func shortcutBindings(for id: String) -> [ShortcutBinding] {
        if let custom = shortcuts?[id] { return custom == .unassigned ? [] : [custom] }
        return defaultShortcuts(for: id)
    }

    private static let standardShortcuts: [String: ShortcutBinding] = [
        "newTab": .init("t", .command), "closeTab": .init("w", [.command, .shift]),
        "folder": .init("n", [.command, .shift]), "copyAcross": .init("c", [.command, .option]),
        "moveAcross": .init("m", [.command, .option]), "list": .init("1", .command),
        "clipboardHistory": .init("v", [.command, .option, .shift]),
        "icons": .init("2", .command), "columns": .init("3", .command), "hidden": .init(".", [.command, .shift]),
        "split": .init("d", [.command, .shift]), "switchPane": .init("tab", .option),
        "inspector": .init("i", [.command, .option]), "back": .init("[", .command), "forward": .init("]", .command),
        "parent": .init("up", .command), "search": .init("f", .command), "focusSidebar": .init("l", [.control, .option]),
        "focusFiles": .init("l", [.command, .option]), "previousTab": .init("tab", [.control, .shift]),
        "nextTab": .init("tab", .control), "contextMenu": .init("f10", .shift), "clearSearch": .init("escape")
    ]
}

@MainActor
extension Library {
    var shortcutActions: [ShortcutAction] {
        let file = ["open", "preview", "rename", "folder", "text", "copy", "cut", "paste", "collect", "compress", "extract",
                    "share", "copyAcross", "moveAcross", "compare", "directorySync", "diskSurvey", "gitStatus", "externalDiff",
                    "checksum", "trash", "path", "info", "conditionalSelect", "undo", "selectAll"]
        let tabs = ["newTab", "closeTab", "duplicateTab", "windowTab", "closeOthers", "previousTab", "nextTab", "newLibrary", "workspaces"]
        let view = ["dualBrowse", "directoryTree", "list", "icons", "columns", "hidden", "extensions", "checkboxes", "split", "switchPane", "stack", "inspector",
                    "workspaceModules", "previewModule", "terminal", "tasks", "clipboardHistory", "editMenus", "editToolbar", "actionSearch", "contextMenu"]
        let navigation = ["recentFiles", "back", "forward", "parent", "address", "currentPath", "addressLeaf", "search", "advancedSearch",
                          "clearSearch", "pairRemote", "systemTerminal", "focusSidebar", "focusFiles", "refresh", "pin", "addQuickAccess"]
        let titles = ["newTab": "新建标签", "closeTab": "关闭标签", "previousTab": "上一个标签", "nextTab": "下一个标签",
                      "selectAll": "选择所有文件", "conditionalSelect": "按条件选择…", "newLibrary": "新建资料库…",
                      "workspaces": "工作区…", "diskSurvey": "扫描磁盘占用…", "gitStatus": "Git 状态",
                      "externalDiff": "外部差异工具…", "checksum": "计算校验值…", "extensions": "显示扩展名",
                      "checkboxes": "项目复选框", "switchPane": "切换活动窗格", "workspaceModules": "工作区模块布局…",
                      "previewModule": "显示预览模块", "editMenus": "自定右键菜单…", "editToolbar": "自定工具栏…",
                      "actionSearch": "查找操作…", "contextMenu": "显示右键菜单", "recentFiles": "最近访问", "back": "后退",
                      "forward": "前进", "parent": "向上", "address": "编辑地址", "addressLeaf": "复制末级目录名",
                      "search": "搜索当前目录", "advancedSearch": "高级搜索…", "clearSearch": "清除搜索",
                      "focusSidebar": "聚焦侧栏", "focusFiles": "聚焦文件列表", "addQuickAccess": "增加到快速访问…",
                      "manageRemoteActions": "管理远程动作…", "currentPath": "复制完整地址", "clipboardHistory": "剪贴板历史"]
        let filesOnly: Set<String> = ["open", "preview", "rename", "copy", "cut", "paste", "trash", "selectAll", "contextMenu", "clearSearch"]
        var actions = [(file, "文件操作"), (tabs, "标签与工作区"), (view, "视图"), (navigation, "前往"),
                       (["manageRemoteActions"], "远程动作"), (MenuObject.column.catalog, "详情列表")].flatMap { ids, group in
            ids.map { ShortcutAction(id: $0, title: titles[$0] ?? toolbarCommandName($0), group: group, filesOnly: filesOnly.contains($0)) }
        }
        let base = Set(actions.map(\.id))
        let contexts: [MenuObject] = [.file, .directory, .selection, .searchResult, .remoteFile, .remoteFolder,
                                      .location, .stack, .resourceLibrary, .breadcrumb]
        var added = Set<String>()
        for object in contexts {
            for key in object.catalog where added.insert(key).inserted {
                if !base.contains(key) || ["open", "newTab", "paste", "terminal", "systemTerminal", "path", "preview", "rename", "info"].contains(key) {
                    actions.append(ShortcutAction(id: "context." + key, title: menuCommandName(key), group: "当前项目", filesOnly: true))
                }
            }
        }
        actions += SettingsShortcut.allCases.map {
            ShortcutAction(id: $0.id, title: $0.title, group: "设置")
        }
        actions += remoteActions.map { ShortcutAction(id: "remoteAction.\($0.id)", title: $0.name, group: "远程动作") }
        actions += namedWorkspaces.map { ShortcutAction(id: "workspace.\($0.id)", title: $0.name, group: "标签与工作区") }
        return actions
    }

    func shortcutActions(for binding: ShortcutBinding, using preferences: Preferences) -> [ShortcutAction] {
        let matching = shortcutActions.filter { preferences.matchesShortcut(binding, action: $0.id) }
        return matching.filter { preferences.shortcuts?[$0.id] != nil }
            + matching.filter { preferences.shortcuts?[$0.id] == nil }
    }

    func updateShortcuts(_ change: (inout Preferences) -> Void) throws {
        var updated = settings
        change(&updated)
        let oldConflicts = shortcutConflicts(in: settings)
        if let collision = shortcutConflicts(in: updated).first(where: { !oldConflicts.contains($0) }) {
            throw FileProblem(collision)
        }
        settings = updated
    }

    private func shortcutConflicts(in preferences: Preferences) -> [String] {
        var owners: [ShortcutBinding: String] = [:]
        var conflicts: [String] = []
        for action in shortcutActions {
            for binding in preferences.shortcutBindings(for: action.id) {
                if let owner = owners[binding] {
                    conflicts.append("「\(owner)」和「\(action.title)」同时使用 \(binding.label)。请先调整其中一项。")
                } else { owners[binding] = action.title }
            }
        }
        return conflicts
    }
}

extension Browser {
    func performShortcut(_ event: NSEvent, responder: NSResponder?, openWindow: OpenWindowAction) -> Bool {
        guard let key = ShortcutBinding(event: event), key.isAssignable else { return false }
        let inTerminal = responder is DroppableTerminalView
        let fileInput = responder is FileInputSurface || (pane.remoteLocation != nil && responder is NSTableView)
        if responder is NSTextView || responder is NSTextField {
            if key.reservedForTextEditing { return false }
        }
        for action in library.shortcutActions(for: key, using: settings) {
            let id = action.id
            if id.hasPrefix("settings.") { continue }
            guard (!inTerminal || id == "terminal"), (!action.filesOnly || fileInput) else { continue }
            if id == "undo", settings.shortcuts?[id] == nil,
               key == settings.defaultShortcuts(for: id).last, !fileInput { continue }
            if id == "contextMenu", let actions = (responder as? FileInputSurface)?.actions {
                actions.showKeyboardMenu()
                return true
            }
            guard let command = shortcutCommand(id, openWindow: openWindow), command.enabled else { continue }
            if !event.isARepeat || ["back", "forward", "parent", "previousTab", "nextTab"].contains(id) {
                command.perform()
            }
            return true
        }
        return false
    }

    private func shortcutCommand(_ id: String, openWindow: OpenWindowAction) -> FileCommand? {
        if id.hasPrefix("context.") {
            let key = String(id.dropFirst("context.".count))
            let parts: MenuParts
            if let remote = pane.remoteLocation {
                parts = remoteContextCommands(pane: pane, location: remote, selection: pane.remoteSelection).1
            } else {
                parts = contextCommands(pane: pane, entries: pane.selected).1
            }
            return parts.all.first(where: { $0.key == key })
        }
        if MenuObject.column.catalog.contains(id) { return columnMenu(pane).all.first { $0.key == id } }
        if id.hasPrefix("workspace.") || id.hasPrefix("remoteAction.") {
            return searchableActions(openWindow: openWindow).first(where: { $0.id == id })?.command
        }
        if let command = tabCommands(tab, open: openWindow).all.first(where: { $0.key == id && id != "closeTab" }) { return command }
        return searchableActions(includeContext: false).first(where: { $0.id == id })?.command
    }
}

extension ShortcutBinding {
    var reservedForTextEditing: Bool {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        if !flags.contains(.command) {
            if flags.isSubset(of: [.shift, .option]) {
                return !(key.count > 1 && key.hasPrefix("f") && Int(key.dropFirst()) != nil)
            }
            return flags == .control && ["a", "b", "c", "d", "e", "f", "h", "k", "l", "n", "o", "p", "t", "v", "x", "y", "z"].contains(key)
        }
        if ["left", "right", "up", "down", "delete", "forwarddelete"].contains(key) { return true }
        return flags.isSubset(of: [.command, .shift]) && ["a", "c", "v", "x", "z"].contains(key)
    }
}
