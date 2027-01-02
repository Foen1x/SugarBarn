import AppKit

struct EffectiveShortcut: Identifiable, Equatable {
    let actionID: String
    let binding: ShortcutBinding
    let source: String
    let scope: String
    var id: ShortcutBinding { binding }
}

struct ShortcutCollision: Hashable {
    let binding: ShortcutBinding
    let owners: [String]
}

extension ShortcutBinding {
    init?(query: String) {
        var text = query.lowercased().filter { !$0.isWhitespace }
        let modifiers: [(String, NSEvent.ModifierFlags)] = [
            ("command", .command), ("cmd", .command), ("⌘", .command),
            ("control", .control), ("ctrl", .control), ("⌃", .control),
            ("option", .option), ("opt", .option), ("alt", .option), ("⌥", .option),
            ("shift", .shift), ("⇧", .shift)
        ]
        var flags: NSEvent.ModifierFlags = []
        while let (prefix, flag) = modifiers.first(where: { text.hasPrefix($0.0) }) {
            flags.insert(flag)
            text.removeFirst(prefix.count)
            if text.count > 1 && ["+", "-"].contains(text.first!) { text.removeFirst() }
        }
        let aliases = ["enter": "return", "backspace": "delete", "del": "forwarddelete", "esc": "escape", "回车": "return", "向前删除": "forwarddelete"]
        let key = aliases[text] ?? Self.specialKeys.values.first(where: { Self($0).label.lowercased() == text }) ?? text
        guard key.count == 1 || Self.specialKeys.values.contains(key) else { return nil }
        self.init(key, flags)
        guard isAssignable else { return nil }
    }
}

extension Preferences {
    func effectiveShortcuts(_ action: ShortcutAction, global: Bool) -> [EffectiveShortcut] {
        let custom = shortcuts?[action.id] != nil
        return shortcutBindings(for: action.id).enumerated().map { index, key in
            let scope: String
            if action.id == ClipboardHotKey.action { scope = global ? "全局" : "应用内（全局未注册）" }
            else if action.id.hasPrefix("settings.") { scope = "对应设置页" }
            else if action.filesOnly || action.id == "undo" && index > 0 {
                scope = action.id.hasPrefix("context.") ? "文件区 · 按当前项目" : "文件区 · 按可用命令"
            } else if action.id == "terminal" { scope = "主窗口及终端" }
            else { scope = key.reservedForTextEditing ? "主窗口 · 文本编辑优先" : "主窗口 · 终端除外" }
            return EffectiveShortcut(actionID: action.id, binding: key, source: custom ? "自定义" : index == 0 ? "预设" : "备用", scope: scope)
        }
    }

    func matches(_ action: ShortcutAction, query: String, modified: Bool) -> Bool {
        if modified && shortcuts?[action.id] == nil { return false }
        if query.isEmpty { return true }
        if let key = ShortcutBinding(query: query) { return matchesShortcut(key, action: action.id) }
        return action.title.localizedCaseInsensitiveContains(query) || action.group.localizedCaseInsensitiveContains(query)
    }
}

extension Library {
    func shortcutConflicts(in preferences: Preferences) -> Set<ShortcutCollision> {
        var owners: [ShortcutBinding: Set<String>] = [:]
        var conflicts = Set<ShortcutCollision>()
        for action in shortcutActions {
            for binding in preferences.shortcutBindings(for: action.id) {
                for owner in owners[binding] ?? [] where owner != action.id {
                    conflicts.insert(.init(binding: binding, owners: [owner, action.id].sorted()))
                }
                owners[binding, default: []].insert(action.id)
            }
        }
        return conflicts
    }

    func newShortcutConflicts(_ proposed: Preferences) -> [String] {
        let added = shortcutConflicts(in: proposed).subtracting(shortcutConflicts(in: settings))
        guard !added.isEmpty else { return [] }
        let actions = shortcutActions
        return added.map { pair in
            let names = pair.owners.map { id in actions.first { $0.id == id }?.title ?? id }
            return names.joined(separator: "、") + " 同时使用 " + pair.binding.label
        }.sorted()
    }
}
