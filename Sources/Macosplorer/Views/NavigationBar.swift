import AppKit
import FileCore
import SwiftUI

struct NavigationBar: View {
    let browser: Browser
    @State private var editingPath = false
    @State private var addressRequest = 0
    @FocusState private var fieldFocus: TextFocus?

    private var pane: Pane { browser.pane }

    var body: some View {
        HStack(spacing: 8) {
            historyButton("后退", icon: "chevron.left", entries: pane.historyBack)
            historyButton("前进", icon: "chevron.right", entries: pane.historyForward)
            Button("向上", systemImage: "arrow.up") { browser.goUp() }
                .labelStyle(.iconOnly).disabled(pane.directory?.path == nil || pane.directory?.path == "/").help("打开上级目录")
            HStack(spacing: 5) {
                if editingPath {
                    AddressField(path: pane.directory?.path ?? pane.location?.url.path ?? "", request: addressRequest,
                                 submit: { path in
                                     if browser.openAddress(path) { editingPath = false }
                                 }, dismiss: {
                                     editingPath = false
                                     browser.focusOrReport(.files)
                                 })
                } else {
                    breadcrumbs
                }
                Button("编辑路径", systemImage: "pencil.line") { editAddress() }
                    .labelStyle(.iconOnly).help("编辑路径 \(browser.settings.keys.addressHint)")
                    .disabled(pane.isHome && editingPath)
            }
            .padding(.leading, 7).padding(.trailing, 3).frame(height: 29)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5)))
            HStack(spacing: 3) {
                Menu {
                    ForEach(SearchScope.allCases) { scope in
                        Button { pane.applySearch(pane.filter, scope: scope) } label: {
                            if pane.scope == scope { Label(scope.rawValue, systemImage: "checkmark") }
                            else { Text(scope.rawValue) }
                        }
                    }
                } label: {
                    Image(systemName: "magnifyingglass").accessibilityLabel("搜索范围")
                }
                .menuStyle(.borderlessButton).fixedSize()
                TextField(pane.scope.rawValue, text: Binding(get: { pane.filter }, set: { pane.applySearch($0) }))
                    .textFieldStyle(.plain)
                    .focused($fieldFocus, equals: .search)
                    .onExitCommand { pane.applySearch(""); browser.focusOrReport(.files) }
                    .onSubmit { browser.focusOrReport(.files) }
                    .accessibilityLabel(pane.scope.rawValue)
                if pane.searching {
                    Button("取消搜索", systemImage: "stop.circle") { pane.stopSearch() }
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("取消搜索")
                }
                if !pane.filter.isEmpty {
                    Button("清除搜索", systemImage: "xmark.circle.fill") { pane.applySearch(""); browser.focusOrReport(.files) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("清除搜索")
                }
            }
            .padding(.horizontal, 7).frame(width: 235, height: 29)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5)))
            .disabled(pane.directory == nil)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 11).padding(.vertical, 7)
        .onChange(of: browser.focusRevision) { _, _ in
            switch browser.focusTarget {
            case .address: editAddress()
            case .search: editingPath = false; fieldFocus = .search
            case .files, .sidebar, .terminal: editingPath = false; fieldFocus = nil
            }
        }
        .onChange(of: pane.id) { _, _ in editingPath = false }
    }

    private var breadcrumbs: some View {
        let path = pane.directory ?? pane.location?.url
        return ScrollView(.horizontal) {
            HStack(spacing: 4) {
                if let path {
                    ForEach(Array(ancestors(path).enumerated()), id: \.offset) { index, url in
                        if index > 0 { Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.secondary) }
                        Button(index == 0 ? "/" : url.lastPathComponent) { browser.go(url) }
                            .buttonStyle(.plain).help(url.path)
                            .contextMenu {
                                Button("复制此级路径") { browser.copyPaths([url]) }
                                Button("在新标签打开") { browser.openTab(LocationReference(url)) }
                                Button("在此处打开终端") { browser.showTerminal(at: url) }
                            }
                    }
                } else { Text("主页").foregroundStyle(.secondary) }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity)
        .accessibilityLabel("路径")
    }

    private func ancestors(_ url: URL) -> [URL] {
        var segments = [URL(fileURLWithPath: "/", isDirectory: true)]
        for component in url.pathComponents.dropFirst() {
            if let last = segments.last { segments.append(last.appendingPathComponent(component, isDirectory: true)) }
        }
        return segments
    }

    private func editAddress() {
        editingPath = true
        fieldFocus = nil
        addressRequest += 1
    }

    private func historyButton(_ title: String, icon: String, entries: [(Int, LocationReference?)]) -> some View {
        HistoryButton(title: title, icon: icon, commands: entries.map { entry in
            FileCommand(title: entry.1?.url.path ?? "主页", icon: entry.1 == nil ? "house" : "folder") {
                browser.goHistory(entry.0)
            }
        }).frame(width: 25, height: 26)
    }
}

private struct HistoryButton: NSViewRepresentable {
    let title: String
    let icon: String
    let commands: [FileCommand]

    func makeNSView(context: Context) -> Control {
        let button = Control()
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName: icon, accessibilityDescription: title)
        button.target = button
        button.action = #selector(Control.go)
        button.setAccessibilityLabel(title)
        button.toolTip = "\(title) · 按住查看历史"
        return button
    }

    func updateNSView(_ button: Control, context: Context) {
        button.commands = commands
        button.isEnabled = !commands.isEmpty
    }

    final class Control: NSButton {
        var commands: [FileCommand] = []

        @objc func go() { commands.first?.perform() }

        override func menu(for event: NSEvent) -> NSMenu? {
            commands.isEmpty ? nil : commandMenu(commands)
        }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled, let window else { return }
            highlight(true)
            defer { highlight(false) }
            let deadline = Date(timeIntervalSinceNow: 0.45)
            let next = window.nextEvent(matching: .leftMouseUp, until: deadline, inMode: .eventTracking, dequeue: true)
            if let next {
                if bounds.contains(convert(next.locationInWindow, from: nil)) { go() }
            } else if let menu = menu(for: event) {
                menu.popUp(positioning: nil, at: NSPoint(x: bounds.minX, y: bounds.minY), in: self)
            }
        }
    }
}

private struct AddressField: NSViewRepresentable {
    let path: String
    let request: Int
    let submit: (String) -> Void
    let dismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = "输入路径"
        field.setAccessibilityLabel("地址栏")
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.source = self
        guard coordinator.request != request else { return }
        coordinator.request = request
        field.stringValue = path
        DispatchQueue.main.async {
            guard field.window != nil, coordinator.request == request else { return }
            field.selectText(nil)
            if let editor = field.currentEditor() as? NSTextView {
                editor.setSelectedRange(NSRange(location: 0, length: (editor.string as NSString).length))
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var source: AddressField
        var request = -1
        init(_ source: AddressField) { self.source = source }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if command == #selector(NSResponder.insertNewline(_:)) {
                source.submit(textView.string)
                return true
            }
            if command == #selector(NSResponder.cancelOperation(_:)) {
                source.dismiss()
                return true
            }
            return false
        }
    }
}

struct CommandBar: View {
    let browser: Browser
    @State private var menuRevision = 0
    @State private var pasteboardChange = -1
    @FocusState private var focusedTransfer: TransferKind?
    private let pasteboardTimer = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { geometry in
            let pane = browser.pane
            let entries = pane.selected
            let items = commands(pane, entries: entries)
            let transfers = browser.tab.split ? [browser.transferCommand(.copy, pane: pane, entries: entries),
                                                 browser.transferCommand(.move, pane: pane, entries: entries)] : []
            let showTransfers = !transfers.isEmpty && geometry.size.width >= 635
            let reserved: CGFloat = showTransfers ? 400 : 141
            let count = max(2, min(items.count, Int((geometry.size.width - reserved) / 37)))
            let overflow = (showTransfers ? [] : transfers) + Array(items.dropFirst(count))
            HStack(spacing: 4) {
                tool(browser.createCommand(pane.directory, folder: true))
                commandPicker([browser.createCommand(pane.directory, folder: true), browser.createCommand(pane.directory, folder: false)],
                              title: "新建选项", icon: "chevron.down", compact: true)
                ForEach(Array(items.prefix(count).enumerated()), id: \.offset) { _, command in
                    tool(command)
                }
                if !overflow.isEmpty {
                    commandPicker(overflow, title: "更多", icon: "ellipsis.circle")
                }
                Spacer(minLength: 0)
                if showTransfers {
                    transferButton(transfers[0], kind: .copy)
                    transferButton(transfers[1], kind: .move)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 34)
        .padding(.horizontal, 9)
        .onReceive(pasteboardTimer) { _ in
            let change = NSPasteboard.general.changeCount
            if change != pasteboardChange {
                pasteboardChange = change
                menuRevision += 1
                FileClipboard.shared.refresh()
            }
        }
    }

    private func commands(_ pane: Pane, entries: [FileEntry]) -> [FileCommand] {
        _ = menuRevision
        _ = FileClipboard.shared.cutPaths
        _ = FileClipboard.shared.revision
        return [
            browser.copyCommand(entries),
            browser.copyCommand(entries, cut: true),
            browser.pasteCommand(pane.directory),
            browser.renameCommand(entries, pane: pane),
            browser.previewCommand(entries),
            browser.stackCommand(entries),
            browser.trashCommand(entries),
            FileCommand(title: browser.tab.split ? "关闭双窗格" : "打开双窗格", icon: "rectangle.split.2x1",
                        hint: "⇧⌘D", selected: browser.tab.split) { browser.toggleSplit() },
            FileCommand(title: pane.viewMode == .details ? "切换到图标视图" : "切换到详情列表",
                        icon: pane.viewMode == .details ? "square.grid.2x2" : "list.bullet",
                        reason: pane.isHome ? "当前为主页" : nil) {
                pane.viewMode = pane.viewMode == .details ? .icons : .details
                browser.focus(.files)
            },
            FileCommand(title: "刷新", icon: "arrow.clockwise", reason: pane.directory == nil ? "当前无可用目录" : nil) { pane.reload() },
            FileCommand(title: browser.operations.undoAction?.title ?? "撤销", icon: "arrow.uturn.backward",
                        reason: browser.operations.undoAction == nil || browser.operations.running ? "没有可用的撤销" : nil) { browser.operations.undo() },
            browser.terminalCommand(pane.directory, targeted: false),
            FileCommand(title: "显示暂存区", icon: "tray.full", selected: browser.bottom == .stack) { browser.toggleStack() },
            FileCommand(title: "任务中心", icon: "list.bullet.rectangle") { browser.showingTasks = true },
            FileCommand(title: "复制当前路径", icon: "link", reason: pane.directory == nil ? "当前无可用目录" : nil) {
                if let url = pane.directory { browser.copyPaths([url]) }
            }
        ] + [browser.hiddenCommand()] + browser.sortCommands(pane) + browser.groupCommands(pane)
    }

    private func commandPicker(_ commands: [FileCommand], title: String, icon: String, compact: Bool = false) -> some View {
        Menu {
            ForEach(Array(commands.enumerated()), id: \.offset) { _, command in
                Button(command.menuTitle, systemImage: command.selected ? "checkmark" : command.icon,
                       action: command.perform)
                    .disabled(!command.enabled)
                    .help(command.detail ?? command.reason ?? "")
            }
        } label: {
            if compact { Image(systemName: icon).font(.system(size: 8)) }
            else { Label(title, systemImage: icon) }
        }
        .menuIndicator(compact ? .hidden : .visible)
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel(title)
        .help(title)
    }

    private func transferButton(_ command: FileCommand, kind: TransferKind) -> some View {
        Button(action: command.perform) {
            Label(command.title, systemImage: browser.tab.onRight ? "arrow.left" : "arrow.right")
                .font(.caption).lineLimit(1).truncationMode(.middle)
        }
        .buttonStyle(.borderless)
        .disabled(!command.enabled)
        .focused($focusedTransfer, equals: kind)
        .accessibilityHint([command.detail, command.reason, command.hint].compactMap { $0 }.joined(separator: "，"))
        .help([command.detail, command.reason, command.hint].compactMap { $0 }.joined(separator: "\n"))
        .frame(maxWidth: 155)
        .overlay(alignment: .bottom) {
            if focusedTransfer == kind, let path = command.detail {
                Text(path).font(.caption).padding(5).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                    .fixedSize().offset(y: 24).allowsHitTesting(false)
            }
        }
    }

    private func tool(_ command: FileCommand) -> some View {
        let isAcross = command.title.hasPrefix("复制到") || command.title.hasPrefix("移动到")
        return Button(action: command.perform) {
            Image(systemName: command.icon)
                .font(.system(size: 14)).frame(width: 33, height: 27)
                .overlay(alignment: .bottomTrailing) {
                    if isAcross { Image(systemName: browser.tab.onRight ? "arrow.left" : "arrow.right").font(.system(size: 7)).padding(2) }
                }
        }
        .buttonStyle(.borderless)
        .disabled(!command.enabled)
        .background(command.selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .accessibilityLabel(command.title)
        .accessibilityAddTraits(command.selected ? .isSelected : [])
        .accessibilityHint(command.reason ?? command.hint)
        .help(command.reason.map { "\(command.title) · \($0)" } ?? command.title)
    }
}
