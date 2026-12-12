import AppKit
import FileCore
import SwiftUI

@MainActor
struct FileCommand {
    let title: String
    let icon: String
    var hint = ""
    var reason: String?
    var destructive = false
    var detail: String?
    var selected = false
    let perform: () -> Void

    var enabled: Bool { reason == nil }
    var menuTitle: String {
        let label = reason.map { "\(title)（\($0)）" } ?? title
        return hint.isEmpty ? label : "\(label)    \(hint)"
    }

    func validating(_ references: [FileReference]) -> Self {
        Self(title: title, icon: icon, hint: hint, reason: reason, destructive: destructive, detail: detail, selected: selected) {
            do {
                for reference in references { _ = try reference.resolve() }
                perform()
            } catch { showError("项目已不可用", error.localizedDescription) }
        }
    }
}

@MainActor
final class ActionMenuItem: NSMenuItem {
    private let perform: () -> Void

    init(_ command: FileCommand) {
        perform = command.perform
        super.init(title: command.menuTitle, action: #selector(call), keyEquivalent: "")
        target = self
        isEnabled = command.enabled
        image = NSImage(systemSymbolName: command.icon, accessibilityDescription: nil)
        state = command.selected ? .on : .off
        toolTip = [command.detail, command.reason].compactMap { $0 }.joined(separator: "\n")
    }

    required init(coder: NSCoder) { fatalError("ActionMenuItem uses a command closure") }
    @objc private func call() { perform() }
}

@MainActor
func commandMenu(_ commands: [FileCommand], more: [FileCommand] = [], last: [FileCommand] = []) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    commands.forEach { menu.addItem(ActionMenuItem($0)) }
    if !more.isEmpty {
        if !commands.isEmpty { menu.addItem(.separator()) }
        let item = NSMenuItem(title: "更多", action: nil, keyEquivalent: "")
        item.submenu = commandMenu(more)
        menu.addItem(item)
    }
    if !last.isEmpty {
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        last.forEach { menu.addItem(ActionMenuItem($0)) }
    }
    return menu
}

struct KeyboardContextMenu: ViewModifier {
    let menu: () -> NSMenu
    @State private var anchor = NSView()

    func body(content: Content) -> some View {
        content
            .background(MenuAnchor(view: anchor))
            .onKeyPress { press in
                let code = press.key.character.unicodeScalars.first?.value
                let shortcut = code == UInt32(NSF10FunctionKey) && press.modifiers == .shift
                guard shortcut || code == UInt32(NSMenuFunctionKey), anchor.window != nil else { return .ignored }
                let popup = menu()
                guard !popup.items.isEmpty else { return .ignored }
                popup.popUp(positioning: nil, at: NSPoint(x: 4, y: anchor.bounds.maxY), in: anchor)
                return .handled
            }
    }

    private struct MenuAnchor: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }
}

extension Browser {
    func focusOrReport(_ target: FocusTarget) {
        if target == .files && pane.isHome { focus(.sidebar) } else { focus(target) }
    }

    func transferCommand(_ kind: TransferKind, pane: Pane, entries: [FileEntry]) -> FileCommand {
        let onRight = tab.right?.id == pane.id
        let opposite = tab.split ? (onRight ? tab.left : tab.right) : nil
        let destination = opposite?.directory
        let direction = onRight ? "左侧" : "右侧"
        var label = opposite?.location?.name
        if let destination, label == pane.location?.name {
            label = "\(destination.deletingLastPathComponent().lastPathComponent)/\(destination.lastPathComponent)"
        }
        let title = "\(kind.title)到\(direction)" + (label.map { " · \($0)" } ?? "")
        let reason: String?
        if opposite == nil { reason = "需要双窗格" }
        else if destination == nil { reason = "目标位置不可用" }
        else if opposite?.writable != true { reason = "目标只读或无写入权限" }
        else if kind == .move, let source = pane.directory, let destination,
                let lhs = try? FileIdentity(source, follow: true),
                let rhs = try? FileIdentity(destination, follow: true), lhs.sameObject(as: rhs) {
            reason = "来源和目标为同一目录"
        } else if entries.isEmpty { reason = "请先选择项目" }
        else if kind == .move { reason = writeIssue(entries) }
        else { reason = nil }
        return FileCommand(title: title, icon: kind == .copy ? "document.on.document" : "arrow.right",
                           hint: kind == .copy ? "⌥⌘C" : "⌥⌘M", reason: reason,
                           detail: destination?.path ?? opposite?.location?.url.path) { [weak self] in
            guard let self, let destination, self.check(entries) else { return }
            self.transfer(entries.map(\.url), to: destination, kind: kind)
        }
    }

    func copyCommand(_ entries: [FileEntry], cut: Bool = false) -> FileCommand {
        let name = cut ? "剪切" : "复制"
        return FileCommand(title: entries.isEmpty ? name : "\(name) \(entries.count) 项",
                           icon: cut ? "scissors" : "document.on.document",
                           hint: cut ? settings.keys.cutHint : settings.keys.copyHint,
                           reason: entries.isEmpty ? "请先选择项目" : cut ? writeIssue(entries) : nil) { [weak self] in
            guard let self, self.check(entries) else { return }
            FileClipboard.shared.write(entries.map(\.url), moving: cut)
        }
    }

    func pasteCommand(_ directory: URL?) -> FileCommand {
        let reason: String?
        if directory == nil { reason = "当前无可用目录" }
        else if let directory, !canWrite(directory) { reason = "目标只读或无写入权限" }
        else if FileClipboard.shared.contents.isEmpty { reason = "剪贴板没有文件" }
        else { reason = nil }
        return FileCommand(title: directory.map { "粘贴到 \($0.lastPathComponent.isEmpty ? "/" : $0.lastPathComponent)" } ?? "粘贴",
                           icon: "clipboard", hint: settings.keys.pasteHint, reason: reason) { [weak self] in
            guard let self, let directory else { return }
            FileClipboard.shared.paste(using: self, to: directory)
        }
    }

    func writeIssue(_ entries: [FileEntry]) -> String? {
        let byParent = Dictionary(grouping: entries) { $0.url.deletingLastPathComponent().path }
        let blocked = byParent.filter { !canWrite(URL(fileURLWithPath: $0.key)) }.values.flatMap { $0 }
        guard !blocked.isEmpty else { return nil }
        let listed = blocked.prefix(4).map(\.name).joined(separator: "、")
        return "\(listed)\(blocked.count > 4 ? "等 \(blocked.count) 项" : "") 的来源只读或无写入权限"
    }

    func renameCommand(_ entries: [FileEntry], pane: Pane) -> FileCommand {
        FileCommand(title: "重命名", icon: "pencil", hint: settings.keys.renameHint,
                    reason: entries.count != 1 ? "请选择一个项目" : writeIssue(entries)) { [weak self] in
            guard let self, let entry = entries.first, self.check([entry]) else { return }
            pane.renameItem = FileReference(entry.url)
            pane.renameRequest += 1
        }
    }

    func createCommand(_ directory: URL?, folder: Bool) -> FileCommand {
        FileCommand(title: folder ? "新建文件夹" : "新建空白文本文件",
                    icon: folder ? "folder.badge.plus" : "doc.badge.plus",
                    reason: directory.map(canWrite) == true ? nil : "目录不可写") { [weak self] in
            if let directory { self?.create(in: directory, folder: folder) }
        }
    }

    func previewCommand(_ entries: [FileEntry]) -> FileCommand {
        FileCommand(title: "快速查看", icon: "eye", hint: "空格", reason: entries.isEmpty ? "请先选择项目" : nil) {
            [weak self] in self?.quickLook(entries)
        }
    }

    func stackCommand(_ entries: [FileEntry]) -> FileCommand {
        FileCommand(title: "加入暂存区", icon: "tray.and.arrow.down", reason: entries.isEmpty ? "请先选择项目" : nil) {
            [weak self] in self?.stash(entries)
        }
    }

    func trashCommand(_ entries: [FileEntry]) -> FileCommand {
        FileCommand(title: "移入废纸篓", icon: "trash", hint: settings.keys == .mac ? "⌘⌫" : "Delete",
                    reason: entries.isEmpty ? "请先选择项目" : writeIssue(entries), destructive: true) {
            [weak self] in self?.trash(entries)
        }
    }

    func terminalCommand(_ directory: URL?, targeted: Bool = true) -> FileCommand {
        FileCommand(title: targeted ? "在此处打开终端" : "显示终端", icon: "terminal",
                    hint: targeted ? "" : settings.terminalShortcut.rawValue,
                    reason: directory == nil && terminal == nil ? "请选择可访问的文件夹" : nil) { [weak self] in
            self?.showTerminal(at: targeted ? directory : nil)
        }
    }

    func contextMenu(pane: Pane, entries: [FileEntry]) -> NSMenu {
        if entries.isEmpty {
            let directory = pane.directory.map { FileReference($0, follow: true) }
            let actions = [createCommand(pane.directory, folder: true), pasteCommand(pane.directory),
                           terminalCommand(pane.directory)].map { $0.validating(directory.map { [$0] } ?? []) }
            return commandMenu(actions + [FileCommand(title: "刷新", icon: "arrow.clockwise") { pane.reload() }],
                more: [createCommand(pane.directory, folder: false).validating(directory.map { [$0] } ?? []),
                       hiddenCommand()] + sortCommands(pane) + groupCommands(pane))
        }
        let references = entries.map { FileReference($0.url) }
        func checked(_ commands: [FileCommand]) -> [FileCommand] { commands.map { $0.validating(references) } }
        let open = FileCommand(title: "打开", icon: "arrow.up.forward.app", hint: settings.keys.openHint) { self.open(entries) }
        let path = FileCommand(title: entries.count == 1 ? "复制路径" : "复制完整路径", icon: "link") {
            guard self.check(entries) else { return }; self.copyPaths(entries.map(\.url))
        }
        let copy = copyCommand(entries)
        let cut = copyCommand(entries, cut: true)
        let trash = trashCommand(entries)
        let stack = stackCommand(entries)
        let preview = previewCommand(entries)
        let targetReferences = other?.directory.map { [FileReference($0, follow: true)] } ?? []
        let across = transferCommand(.copy, pane: pane, entries: entries).validating(targetReferences)
        let move = transferCommand(.move, pane: pane, entries: entries).validating(targetReferences)
        if entries.count > 1 {
            return commandMenu(checked([copy, stack, across]), more: checked([open, preview, cut, path, move]), last: checked([trash]))
        }
        let entry = entries[0]
        var more = [copy, cut]
        more += [
            FileCommand(title: "获取信息", icon: "info.circle") { if self.check([entry]) { self.info = entry } },
            FileCommand(title: "在访达中显示", icon: "finder") {
                if self.check([entry]) { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
            }
        ]
        if entry.browsable {
            let directory = directoryCommands(entry.url, at: pane)
            let first = pane.isSearch ? [open, locateCommand(entry), path, stack] : directory
            let additional = pane.isSearch ? Array(directory.dropFirst()) : [stack]
            return commandMenu(checked(first),
                more: checked([pasteCommand(entry.url), path] + more + additional + [renameCommand(entries, pane: pane), across, move]),
                last: checked([trash]))
        }
        more.insert(.init(title: "选择打开方式…", icon: "app.dashed") { self.openWith(entry) }, at: 0)
        more.append(.init(title: "加入收藏", icon: "star") { if self.check([entry]) { self.library.favorite(entry.url) } })
        let first = pane.isSearch
            ? [open, locateCommand(entry), path, stack]
            : [open, preview, path, stack, renameCommand(entries, pane: pane)]
        if pane.isSearch { more += [preview, renameCommand(entries, pane: pane)] }
        return commandMenu(checked(first), more: checked(more + [across, move]), last: checked([trash]))
    }

    private func locateCommand(_ entry: FileEntry) -> FileCommand {
        .init(title: "打开所在目录并选中", icon: "scope", detail: entry.url.deletingLastPathComponent().path) { self.locate(entry.url) }
    }

    func hiddenCommand() -> FileCommand {
        .init(title: "显示隐藏项", icon: "eye", hint: "⇧⌘.", selected: settings.hidden) {
            self.library.settings.hidden.toggle()
        }
    }

    func sortCommands(_ pane: Pane) -> [FileCommand] {
        DirectorySort.allCases.filter { $0 != .location || pane.isSearch }.map { sort in
            let ascending = pane.sort == sort ? !pane.ascending : true
            let icon = pane.sort == sort ? (pane.ascending ? "chevron.up" : "chevron.down") : "arrow.up.arrow.down"
            return .init(title: "按\(sort.rawValue)排序", icon: icon) { pane.setSort(sort, ascending: ascending) }
        }
    }

    func groupCommands(_ pane: Pane) -> [FileCommand] {
        FileGrouping.allCases.map { group in
            .init(title: group.rawValue, icon: "rectangle.3.group", selected: pane.grouping == group) {
                pane.setGrouping(group)
            }
        }
    }

    func directoryCommands(_ url: URL, at pane: Pane) -> [FileCommand] {
        [
            .init(title: "打开", icon: "folder") { self.go(url) },
            .init(title: "在新标签打开", icon: "plus.square.on.square") { self.openTab(LocationReference(url)) },
            .init(title: "在另一窗格打开", icon: "rectangle.split.2x1") {
                if !self.tab.split { self.toggleSplit() }
                if let other = self.other { self.navigate(LocationReference(url), in: other, focusFiles: false) }
            },
            terminalCommand(url),
            .init(title: "固定到快速访问", icon: "pin", reason: library.pins.contains(where: { $0.id == url.path }) ? "已固定" : nil) {
                self.library.pin(url)
            }
        ]
    }

    func directoryDetails(_ url: URL) -> [FileCommand] {
        [
            pasteCommand(url),
            .init(title: "复制路径", icon: "link") { self.copyPaths([url]) },
            .init(title: "获取信息", icon: "info.circle") { self.info = try? FileEntry(url) }
        ]
    }

    func handleKey(_ event: NSEvent, pane: Pane, showContext: () -> Void) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let preset = settings.keys
        let fileModifier: NSEvent.ModifierFlags = preset == .mac ? .command : .control
        let entries = pane.selected
        func execute(_ command: FileCommand) { if command.enabled { command.perform() } }

        if flags == fileModifier {
            switch key {
            case "z": operations.undo(); return true
            case "a": pane.selection.formUnion(pane.rows.map(\.id)); return true
            case "c": execute(copyCommand(entries)); return true
            case "x": execute(copyCommand(entries, cut: true)); return true
            case "v": execute(pasteCommand(pane.directory)); return true
            case "l": focus(.address); return true
            default: break
            }
        }
        if event.keyCode == 36 || event.keyCode == 76, flags.isEmpty {
            if preset == .mac { execute(renameCommand(entries, pane: pane)) } else { open(entries) }
            return true
        }
        if event.keyCode == 120, flags.isEmpty, preset == .windows { execute(renameCommand(entries, pane: pane)); return true }
        if event.keyCode == 125, flags == .command { open(entries); return true }
        if event.keyCode == 126, flags == .command { goUp(); return true }
        if event.keyCode == 49, flags.isEmpty { quickLook(entries); return true }
        if (event.keyCode == 51 && flags == .command) || (event.keyCode == 117 && preset == .windows && flags.isEmpty) {
            execute(trashCommand(entries)); return true
        }
        let functionKey = event.charactersIgnoringModifiers?.unicodeScalars.first?.value
        if (event.keyCode == 103 && flags == .shift) ||
            (flags.isEmpty && (event.keyCode == 110 || functionKey == UInt32(NSMenuFunctionKey))) {
            showContext(); return true
        }
        if event.keyCode == 53, flags.isEmpty, !pane.query.isEmpty { pane.applySearch(""); return true }
        return false
    }
}
