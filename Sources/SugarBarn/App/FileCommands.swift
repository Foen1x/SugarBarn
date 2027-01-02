import AppKit
import FileCore
import SwiftUI

@MainActor
struct FileCommand {
    let title: String
    let icon: String
    var hint = ""
    var key: String?
    var reason: String?
    var destructive = false
    var detail: String?
    var selected = false
    var perform: () -> Void

    var enabled: Bool { reason == nil }
    var menuImage: NSImage {
        var symbol = icon
        switch icon {
        case "document.on.document": symbol = "doc.on.doc"
        case "finder": symbol = "macwindow"
        default: break
        }
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ??
            NSImage(systemSymbolName: "circle", accessibilityDescription: nil) ?? NSImage(size: NSSize(width: 16, height: 16))
    }
    var menuTitle: String {
        let label = reason.map { "\(title)（\($0)）" } ?? title
        return hint.isEmpty ? label : "\(label)    \(hint)"
    }

    func identified(_ key: String) -> Self {
        var command = self
        command.key = key
        return command
    }

    func validating(_ references: [FileReference]) -> Self {
        Self(title: title, icon: icon, hint: hint, key: key, reason: reason, destructive: destructive, detail: detail, selected: selected) {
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
    let commandKey: String?

    init(_ command: FileCommand) {
        perform = command.perform
        commandKey = command.key
        super.init(title: command.menuTitle, action: #selector(call), keyEquivalent: "")
        target = self
        isEnabled = command.enabled
        image = command.menuImage
        state = command.selected ? .on : .off
        toolTip = [command.detail, command.reason].compactMap { $0 }.joined(separator: "\n")
    }

    required init(coder: NSCoder) { fatalError("ActionMenuItem uses a command closure") }
    @objc private func call() { perform() }

    func performShortcut() -> Bool {
        guard isEnabled else { return false }
        perform()
        return true
    }
}

@MainActor
func commandMenu(_ commands: [FileCommand], more: [FileCommand] = [], last: [FileCommand] = [],
                 grouped: Bool = false) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    func append(_ commands: [FileCommand]) {
        let groups = grouped ? contextCommandGroups(commands) : [commands]
        for (index, group) in groups.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            group.forEach { menu.addItem(ActionMenuItem($0)) }
        }
    }
    append(commands)
    if !last.isEmpty {
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        append(last)
    }
    if !more.isEmpty {
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let item = NSMenuItem(title: "更多", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil)
        item.submenu = commandMenu(more, grouped: grouped)
        menu.addItem(item)
    }
    return menu
}

func contextMenuOrigin(at anchor: NSPoint, size: NSSize, visibleFrame: NSRect) -> NSPoint {
    let width = min(size.width, visibleFrame.width)
    let height = min(size.height, visibleFrame.height)
    let top = anchor.y - size.height >= visibleFrame.minY ? anchor.y : anchor.y + size.height
    return NSPoint(x: min(max(anchor.x, visibleFrame.minX), visibleFrame.maxX - width),
                   y: min(max(top, visibleFrame.minY + height), visibleFrame.maxY))
}

extension NSMenu {
    @discardableResult
    func popUpContextMenu(at point: NSPoint, in view: NSView) -> Bool {
        guard let window = view.window else { return false }
        let anchor = window.convertPoint(toScreen: view.convert(point, to: nil))
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor) }) ?? window.screen ?? NSScreen.main else {
            return popUp(positioning: nil, at: point, in: view)
        }
        var origin = contextMenuOrigin(at: anchor, size: size, visibleFrame: screen.visibleFrame)
        // AppKit positions the first row at the supplied point, with 5 points of padding above it.
        origin.y -= 5
        return popUp(positioning: nil, at: view.convert(window.convertPoint(fromScreen: origin), from: nil), in: view)
    }
}

struct KeyboardContextMenu: ViewModifier {
    var handlesMouse = true
    let menu: () -> NSMenu
    @State private var anchor = MenuTarget()

    func body(content: Content) -> some View {
        content
            .overlay { MenuAnchor(view: anchor, mouseMenu: handlesMouse ? menu : nil).accessibilityHidden(true) }
            .onKeyPress { press in
                guard anchor.window != nil else { return .ignored }
                let key = ShortcutBinding(press: press)
                let settings = Library.shared.settings
                let code = press.key.character.unicodeScalars.first?.value
                let shortcut = settings.matchesShortcut(key, action: "contextMenu")
                let menuKey = code == UInt32(NSMenuFunctionKey) && key.modifiers == 0
                let contextual = settings.shortcuts?.first { $0.key.hasPrefix("context.") && $0.value == key }
                guard shortcut || menuKey || contextual != nil else { return .ignored }
                let popup = menu()
                if let contextual {
                    let id = String(contextual.key.dropFirst("context.".count))
                    return Self.perform(id, in: popup) ? .handled : .ignored
                }
                guard !popup.items.isEmpty else { return .ignored }
                popup.popUpContextMenu(at: NSPoint(x: 4, y: anchor.bounds.maxY), in: anchor)
                return .handled
            }
    }

    static func perform(_ id: String, in menu: NSMenu) -> Bool {
        for item in menu.items {
            if let command = item as? ActionMenuItem, command.commandKey == id { return command.performShortcut() }
            if let submenu = item.submenu, perform(id, in: submenu) { return true }
        }
        return false
    }

    private struct MenuAnchor: NSViewRepresentable {
        let view: MenuTarget
        let mouseMenu: (() -> NSMenu)?
        func makeNSView(context: Context) -> MenuTarget { view }
        func updateNSView(_ nsView: MenuTarget, context: Context) { nsView.makeMenu = mouseMenu }
    }

    private final class MenuTarget: NSView {
        var makeMenu: (() -> NSMenu)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard makeMenu != nil, let event = NSApp.currentEvent,
                  event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
            return super.hitTest(point)
        }

        override func rightMouseDown(with event: NSEvent) { showMenu(for: event) }
        override func mouseDown(with event: NSEvent) { showMenu(for: event) }

        private func showMenu(for event: NSEvent) {
            makeMenu?().popUpContextMenu(at: convert(event.locationInWindow, from: nil), in: self)
        }
    }
}

struct ContextPaneActivation: NSViewRepresentable {
    let activate: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.activate = activate }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.removeMonitor() }

    final class MonitorView: NSView {
        var activate: (() -> Void)?
        private var monitor: Any?

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                if let self, event.window === self.window, self.bounds.contains(self.convert(event.locationInWindow, from: nil)),
                   event.type == .rightMouseDown || event.modifierFlags.contains(.control) {
                    self.activate?()
                }
                return event
            }
        }
    }
}

extension Browser {
    func focusOrReport(_ target: FocusTarget) {
        if target == .files && pane.isHome { focus(.sidebar) } else { focus(target) }
    }

    func transferCommand(_ kind: TransferKind, pane: Pane, entries: [FileEntry]) -> FileCommand {
        let onRight = tab.right?.id == pane.id
        let opposite = tab.split ? (onRight ? tab.left : tab.right) : nil
        if let command = remoteTransferCommand(kind, source: pane, opposite: opposite, entries: entries) { return command }
        let destination = opposite?.directory
        let target = destination.map { FileReference($0, follow: true) }
        let sourceTab = tab.id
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
        else if let source = pane.directory, let destination,
                let lhs = try? FileIdentity(source, follow: true),
                let rhs = try? FileIdentity(destination, follow: true), lhs.sameObject(as: rhs) {
            reason = "来源和目标为同一目录"
        } else if entries.isEmpty { reason = "请先选择项目" }
        else if kind == .move { reason = writeIssue(entries) }
        else { reason = nil }
        let showsSources = kind == .move && pane.showsSource
        return FileCommand(title: title, icon: kind == .copy ? "document.on.document" : "arrow.right",
                           hint: kind == .copy ? "⌥⌘C" : "⌥⌘M", key: kind == .copy ? "copyAcross" : "moveAcross", reason: reason,
                           detail: destination?.path ?? opposite?.location?.url.path) { [weak self] in
            guard let self, let opposite, let target else { return }
            let sources = entries.map { FileReference($0.url) }
            if showsSources, !self.confirmMove(sources, to: target.location.url) { return }
            guard self.tab.id == sourceTab, self.tab.split,
                  (onRight ? self.tab.left : self.tab.right) === opposite,
                  opposite.directory?.path == target.location.url.path else {
                showError("传输目标已变更", target.location.url.path)
                return
            }
            do {
                let directory = try target.resolve()
                guard self.canWrite(directory) else { throw FileProblem("目标目录不可写 · \(directory.path)") }
                for source in sources { _ = try source.resolve() }
                self.operations.enqueue(sources.map { TransferItem(reference: $0) }, target: target, kind: kind)
            } catch {
                showError("无法传输选中的项目", error.localizedDescription)
            }
        }
    }

    func copyCommand(_ entries: [FileEntry], cut: Bool = false, showsSource: Bool = false) -> FileCommand {
        let name = cut ? "剪切" : "复制"
        return FileCommand(title: entries.isEmpty ? name : "\(name) \(entries.count) 项",
                           icon: cut ? "scissors" : "doc.on.doc",
                           hint: cut ? settings.keys.cutHint : settings.keys.copyHint, key: cut ? "cut" : "copy",
                           reason: entries.isEmpty ? "请先选择项目" : cut ? writeIssue(entries) : nil) { [weak self] in
            guard let self, self.check(entries) else { return }
            FileClipboard.shared.write(entries.map(\.url), moving: cut, showsSource: showsSource)
        }
    }

    func copyNamesCommand(_ entries: [FileEntry]) -> FileCommand {
        FileCommand(title: "复制名称", icon: "textformat", key: "copyName",
                    reason: entries.isEmpty ? "请先选择项目" : nil) { [weak self] in
            guard let self, self.check(entries) else { return }
            self.copyNames(entries)
        }
    }

    func pasteCommand(_ directory: URL?) -> FileCommand {
        let reason: String?
        if directory == nil { reason = "当前无可用目录" }
        else if let directory, !canWrite(directory) { reason = "目标只读或无写入权限" }
        else if !FileClipboard.shared.hasFiles { reason = "剪贴板没有文件" }
        else { reason = nil }
        return FileCommand(title: directory.map { "粘贴到 \($0.lastPathComponent.isEmpty ? "/" : $0.lastPathComponent)" } ?? "粘贴",
                           icon: "clipboard", hint: settings.keys.pasteHint, key: "paste", reason: reason) { [weak self] in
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

    func renameCommand(_ entries: [FileEntry], pane: Pane, inline: Bool = true, reference: FileReference? = nil) -> FileCommand {
        FileCommand(title: entries.count > 1 ? "批量重命名…" : "重命名",
                    icon: "pencil", hint: settings.keys.renameHint, key: "rename",
                    reason: entries.isEmpty ? "请选择项目" : writeIssue(entries)) { [weak self] in
            if entries.count > 1 {
                self?.batchRename = BatchRenameRequest(pane: pane, references: entries.map { FileReference($0.url) })
                return
            }
            guard let self, let entry = entries.first, self.check([entry]) else { return }
            let reference = reference ?? FileReference(entry.url)
            if !inline || pane.showsSource {
                self.renameResult(entry, reference: reference, in: pane)
                return
            }
            pane.renameItem = reference
            pane.renameRequest += 1
        }
    }

    func createCommand(_ directory: URL?, folder: Bool) -> FileCommand {
        FileCommand(title: folder ? "新建文件夹" : "新建空白文本文件",
                    icon: folder ? "folder.badge.plus" : "doc.badge.plus", key: folder ? "folder" : "text",
                    reason: directory.map(canWrite) == true ? nil : "目录不可写") { [weak self] in
            if let directory { self?.create(in: directory, folder: folder) }
        }
    }

    func previewCommand(_ entries: [FileEntry]) -> FileCommand {
        FileCommand(title: "快速查看", icon: "eye", hint: "空格", key: "preview", reason: entries.isEmpty ? "请先选择项目" : nil) {
            [weak self] in self?.quickLook(entries)
        }
    }

    func stackCommand(_ entries: [FileEntry]) -> FileCommand {
        FileCommand(title: "加入暂存区", icon: "tray.and.arrow.down", key: "collect", reason: entries.isEmpty ? "请先选择项目" : nil) {
            [weak self] in self?.stash(entries)
        }
    }

    func inspectorCommand() -> FileCommand {
        FileCommand(title: "检查器", icon: "sidebar.right", hint: "⌥⌘I", key: "inspector", selected: moduleInspectorVisible) {
            if self.workspaceModules.placement(of: .inspector) != .none {
                if self.isWorkspaceModuleVisible(.inspector) { self.hideWorkspaceModule(.inspector) }
                else { self.hiddenWorkspaceModules.remove(.inspector) }
                return
            }
            self.showingInspector.toggle()
            if !self.showingInspector { self.focusOrReport(.files) }
        }
    }

    func trashCommand(_ entries: [FileEntry]) -> FileCommand {
        FileCommand(title: "移入废纸篓", icon: "trash", hint: settings.keys == .mac ? "⌘⌫" : "Delete", key: "trash",
                    reason: entries.isEmpty ? "请先选择项目" : writeIssue(entries), destructive: true) {
            [weak self] in self?.trash(entries)
        }
    }

    func terminalCommand(_ directory: URL?, targeted: Bool = true) -> FileCommand {
        if !targeted, let location = pane.remoteLocation, !moduleTerminalVisible {
            return remoteTerminalCommand(at: location, targeted: false)
        }
        return FileCommand(title: targeted ? "在此处打开终端" : "显示终端", icon: "terminal",
                    hint: targeted ? "" : settings.terminalShortcut.rawValue, key: "terminal",
                    reason: directory == nil && terminal == nil ? "请选择可访问的文件夹" : nil,
                    selected: !targeted && moduleTerminalVisible) { [weak self] in
            self?.showTerminal(at: targeted ? directory : nil)
        }
    }

    func finderInformationCommand(_ urls: [URL]) -> FileCommand {
        FileCommand(title: "显示简介", icon: "info.circle", key: "finderInfo") {
            do { try FinderInformation.show(urls) }
            catch { showError("无法显示简介", error.localizedDescription) }
        }
    }

    func contextMenu(pane: Pane, entries: [FileEntry]) -> NSMenu {
        let (object, parts) = contextCommands(pane: pane, entries: entries)
        return configuredMenu(object, defaults: parts)
    }

    func duplicateCommand(_ sources: [FileReference], in directory: URL?) -> FileCommand {
        let reason: String?
        if let directory {
            if !canWrite(directory) { reason = "当前位置不可写" }
            else if sources.contains(where: { (try? FileOperations.destinationAllowed(source: $0.location.url, directory: directory)) == nil }) {
                reason = "当前位置无法创建这些项目的副本"
            } else { reason = nil }
        } else {
            reason = "当前没有可用目录"
        }
        let target = directory.map { FileReference($0, follow: true) }
        return FileCommand(title: "在当前位置创建副本", icon: "plus.square.on.square", reason: reason,
                           detail: directory?.path) { [weak self] in
            guard let self, let target else { return }
            self.operations.enqueue(sources.map { TransferItem(reference: $0) }, target: target,
                                    kind: .copy, keepsBothOnConflict: true)
        }
    }

    func contextCommands(pane: Pane, entries: [FileEntry]) -> (MenuObject, MenuParts) {
        let (object, defaults) = localCommands(pane: pane, entries: entries)
        return (object, addingDeveloperTools(to: defaults, pane: pane, entries: entries))
    }

    private func localCommands(pane: Pane, entries: [FileEntry]) -> (MenuObject, MenuParts) {
        if entries.isEmpty {
            let directory = pane.directory.map { FileReference($0, follow: true) }
            let references = directory.map { [$0] } ?? []
            let actions = [createCommand(pane.directory, folder: true), pasteCommand(pane.directory)]
                .map { $0.validating(references) }
            return (.background, MenuParts(
                primary: actions + [FileCommand(title: "刷新", icon: "arrow.clockwise", key: "refresh") { pane.refreshContents() }],
                more: [createCommand(pane.directory, folder: false).validating(references),
                       terminalCommand(pane.directory).validating(references), hiddenCommand()] + sortCommands(pane) + groupCommands(pane)))
        }
        let references = entries.map { FileReference($0.url) }
        func checked(_ commands: [FileCommand]) -> [FileCommand] { commands.map { $0.validating(references) } }
        let open = FileCommand(title: "打开", icon: "arrow.up.forward.app", hint: settings.keys.openHint, key: "open") { self.open(entries) }
        let name = copyNamesCommand(entries)
        let path = FileCommand(title: entries.count == 1 ? "复制路径" : "复制完整路径", icon: "link", key: "path") {
            guard self.check(entries) else { return }; self.copyPaths(entries.map(\.url))
        }
        let transfers = [copyCommand(entries), copyCommand(entries, cut: true, showsSource: pane.showsSource),
                         transferCommand(.copy, pane: pane, entries: entries),
                         transferCommand(.move, pane: pane, entries: entries), shareCommand(entries)]
        let trash = trashCommand(entries)
        let stack = stackCommand(entries)
        let preview = previewCommand(entries)
        let rename = renameCommand(entries, pane: pane)
        let standard = [open, preview, name, path, stack, rename]
        let archive = archiveCommand(entries, in: pane)
        if entries.count > 1 {
            return (.selection, MenuParts(primary: checked(standard + transfers),
                more: checked([archive, finderInformationCommand(entries.map(\.url))]),
                last: checked([trash])))
        }
        let entry = entries[0]
        var more = [
            archive,
            FileCommand(title: "获取信息", icon: "info.circle", key: "info") { if self.check([entry]) { self.info = entry } },
            finderInformationCommand([entry.url]),
            FileCommand(title: "在访达中显示", icon: "finder", key: "reveal") {
                if self.check([entry]) { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
            }
        ]
        if entry.browsable {
            let directory = directoryCommands(entry.url, at: pane)
            let first = (pane.showsSource ? [open, locateCommand(entry)] : directory) + [name, path, stack, rename]
            let additional = (pane.showsSource ? Array(directory.dropFirst()) : []) +
                [terminalCommand(entry.url), systemTerminalCommand(entry.url)]
            return (pane.showsSource ? .searchResult : .directory, MenuParts(primary: checked(first + transfers),
                more: checked([pasteCommand(entry.url)] + more + additional +
                    [pinDirectoryCommand(entry.url)]),
                last: checked([trash])))
        }
        more.append(FileCommand(title: "标签与属性", icon: "tag", key: "inspector") {
            if !self.moduleInspectorVisible { self.inspectorCommand().perform() }
        })
        more.insert(contentsOf: [
            .init(title: "选择本次打开方式…", icon: "app.dashed", key: "openWith") { self.openWith(entry) },
            .init(title: "选择类型打开方式…", icon: "app.badge.checkmark", key: "defaultOpenWith") {
                self.openWith(entry, setsDefault: true)
            }
        ], at: 0)
        more.append(.init(title: "加入收藏", icon: "star", key: "favorite") { if self.check([entry]) { self.library.favorite(entry.url) } })
        var first = pane.showsSource ? [open, locateCommand(entry), name, path, stack, rename] : standard
        let extract = archiveCommand(entries, in: pane, extracting: true)
        if extract.enabled { first.append(extract) }
        if pane.showsSource { more.append(preview) }
        return (pane.showsSource ? .searchResult : .file,
                MenuParts(primary: checked(first + transfers), more: checked(more), last: checked([trash])))
    }

    private func locateCommand(_ entry: FileEntry) -> FileCommand {
        .init(title: "打开所在目录并选中", icon: "scope", key: "locate", detail: entry.url.deletingLastPathComponent().path) { self.locate(entry.url) }
    }

    func hiddenCommand() -> FileCommand {
        .init(title: "显示隐藏项", icon: "eye", hint: "⇧⌘.", key: "hidden", selected: settings.hidden) {
            self.library.settings.hidden.toggle()
        }
    }

    func sortCommands(_ pane: Pane) -> [FileCommand] {
        DirectorySort.allCases.filter { $0 != .location || pane.showsSource }.map { sort in
            let selected = !pane.sortsByRecentAccess && pane.sortColumn == nil && pane.sort == sort
            let ascending = selected ? !pane.ascending : true
            let icon = selected ? (pane.ascending ? "chevron.up" : "chevron.down") : "arrow.up.arrow.down"
            return .init(title: "按\(sort.rawValue)排序", icon: icon, key: sort.menuKey) {
                pane.setSort(sort, ascending: ascending, globally: true)
            }
        }
    }

    func columnMenu(_ pane: Pane) -> MenuParts {
        let toggleColumns = DetailColumn.optionalColumns.map { detail in
            FileCommand(title: detail.title + "列", icon: "tablecells", key: "column." + detail.rawValue,
                        selected: pane.visibleColumns.contains(detail)) {
                if !pane.visibleColumns.insert(detail).inserted { pane.visibleColumns.remove(detail) }
            }
        }
        let reset = FileCommand(title: "恢复列宽", icon: "arrow.left.and.right", key: "resetColumns") {
            pane.columnWidths.removeAll()
        }
        let useDefault = FileCommand(title: "使用默认显示列", icon: "arrow.uturn.backward", key: "defaultColumns",
                                     reason: pane.columnOverride == nil ? "正在使用默认显示列" : nil) {
            pane.columnOverride = nil
        }
        return MenuParts(primary: sortCommands(pane) + groupCommands(pane), more: toggleColumns, last: [useDefault, reset])
    }

    func groupCommands(_ pane: Pane) -> [FileCommand] {
        FileGrouping.allCases.map { group in
            .init(title: group.rawValue, icon: "rectangle.3.group", key: group == .none ? "group.none" : "group.type", selected: pane.grouping == group) {
                pane.setGrouping(group)
            }
        }
    }

    func directoryCommands(_ url: URL, at pane: Pane) -> [FileCommand] {
        [
            .init(title: "打开", icon: "folder", key: "open") {
                self.activate(pane)
                self.navigate(LocationReference(url), in: pane)
            },
            .init(title: "在新标签打开", icon: "plus.square.on.square", key: "newTab") { self.openTab(LocationReference(url)) },
            .init(title: "在另一窗格打开", icon: "rectangle.split.2x1", key: "otherPane") {
                self.activate(pane)
                if !self.tab.split { self.toggleSplit() }
                if let other = self.other { self.navigate(LocationReference(url), in: other, focusFiles: false) }
            }
        ]
    }

    private func pinDirectoryCommand(_ url: URL) -> FileCommand {
        .init(title: "固定到快速访问", icon: "pin", key: "pin", reason: library.pins.contains(where: { $0.id == url.path }) ? "已固定" : nil) {
            self.library.pin(url)
        }
    }

    func directoryNodeCommands(_ url: URL, in pane: Pane) -> MenuParts {
        let reference = FileReference(url, follow: true)
        let entries = (try? FileEntry(url)).map { [$0] } ?? []
        let name = copyNamesCommand(entries)
        let path = FileCommand(title: "复制路径", icon: "link", key: "path") { self.copyPaths([url]) }
        let details: [FileCommand] = [
            pasteCommand(url),
            pinDirectoryCommand(url),
            terminalCommand(url),
            archiveCommand(entries, in: pane),
            .init(title: "获取信息", icon: "info.circle", key: "info") { self.info = try? FileEntry(url) },
            finderInformationCommand([url]),
            systemTerminalCommand(url)
        ]
        var commands = directoryCommands(url, at: pane) + [name, path, stackCommand(entries)]
        if url.path != "/", (try? url.resourceValues(forKeys: [.isVolumeKey]))?.isVolume != true {
            commands.append(renameCommand(entries, pane: pane, inline: false))
        }
        commands += [copyCommand(entries), copyCommand(entries, cut: true, showsSource: pane.showsSource), shareCommand(entries)]
        let parts = MenuParts(primary: commands.map { $0.validating([reference]) },
                              more: details.map { $0.validating([reference]) })
        return entries.isEmpty ? parts : addingDeveloperTools(to: parts, pane: pane, entries: entries)
    }


}

extension DirectorySort {
    var menuKey: String {
        switch self {
        case .name: "sort.name"
        case .type: "sort.type"
        case .size: "sort.size"
        case .modified: "sort.modified"
        case .location: "sort.location"
        }
    }
}
