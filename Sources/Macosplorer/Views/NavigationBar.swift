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
                .labelStyle(.iconOnly).disabled(!browser.canGoUp).help("打开上级目录")
            HStack(spacing: 5) {
                if editingPath {
                    AddressField(path: pane.remoteLocation?.path.absolute ?? pane.directory?.path ?? pane.location?.url.path ?? "", request: addressRequest,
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
                        }.disabled(pane.resourceLibraryID != nil && scope != .current)
                    }
                    Divider()
                    Button("高级搜索…") { browser.editAdvancedSearch() }.disabled(pane.resourceLibraryID != nil)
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
                if pane.hasSearch {
                    Button("清除搜索", systemImage: "xmark.circle.fill") { pane.applySearch(""); browser.focusOrReport(.files) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("清除搜索")
                }
            }
            .padding(.horizontal, 7).frame(width: 235, height: 29)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5)))
            .disabled(pane.directory == nil && pane.resourceLibraryID == nil)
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
                if let remote = pane.remoteLocation {
                    Label((pane.remoteMapping?.name ?? "远程位置") + " · " + remote.path.absolute, systemImage: "network")
                        .help(remote.path.absolute)
                } else if pane.resourceLibraryID != nil {
                    Label(pane.title, systemImage: "books.vertical")
                        .help(path.map { "默认存入 · " + $0.path } ?? "未指定默认存入目录")
                } else if let path {
                    ForEach(Array(browser.breadcrumbSegments(path).enumerated()), id: \.offset) { index, url in
                        if index > 0 { Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.secondary) }
                        Button(index == 0 ? "/" : url.lastPathComponent) { browser.go(url) }
                            .buttonStyle(.plain).help(url.path)
                            .contextMenu { ConfiguredMenuActions(browser: browser, object: .breadcrumb, defaults: browser.breadcrumbMenu(url)) }
                            .modifier(KeyboardContextMenu { browser.configuredMenu(.breadcrumb, defaults: browser.breadcrumbMenu(url)) })
                    }
                } else { Text("主页").foregroundStyle(.secondary) }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity)
        .accessibilityLabel("路径")
    }

    private func editAddress() {
        editingPath = true
        fieldFocus = nil
        addressRequest += 1
    }

    private func historyButton(_ title: String, icon: String, entries: [(Int, Pane.HistoryLocation)]) -> some View {
        HistoryButton(title: title, icon: icon, commands: entries.map { entry in
            FileCommand(title: entry.1.title, icon: entry.1.resourceLibraryID == nil ? "folder" : "books.vertical") {
                browser.goHistory(entry.0)
            }
        }).frame(width: 25, height: 26)
    }
}

extension Browser {
    func breadcrumbMenu(_ url: URL) -> MenuParts {
        let reference = FileReference(url, follow: true)
        return MenuParts(primary: [
            FileCommand(title: "复制此级路径", icon: "link", key: "path") { self.copyPaths([url]) },
            FileCommand(title: "在新标签打开", icon: "plus.square", key: "newTab") { self.openTab(LocationReference(url)) },
            self.terminalCommand(url)
        ].map { $0.validating([reference]) })
    }

    func breadcrumbSegments(_ url: URL) -> [URL] {
        var segments = [URL(fileURLWithPath: "/", isDirectory: true)]
        for component in url.pathComponents.dropFirst() {
            if let last = segments.last { segments.append(last.appendingPathComponent(component, isDirectory: true)) }
        }
        return segments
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
    @State private var pasteboardChange = -1
    @FocusState private var focused: UUID?
    private let pasteboardTimer = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()

    var body: some View {
        let _ = pasteboardChange
        let commands = browser.toolbarCommands()
        let stored = browser.library.effectiveToolbar(workspaceID: browser.workspaceID)
        let layout = ToolbarLayout(style: stored.style, items: stored.items.filter {
            $0.kind != .command || ($0.key.flatMap { commands[$0] } != nil)
        })
        GeometryReader { geometry in
            let fitted = layout.fitted(to: geometry.size.width)
            HStack(spacing: 4) {
                ForEach(fitted.visible) { item in
                    switch item.kind {
                    case .command:
                        if let key = item.key, let command = commands[key] {
                            if key == "folder", layout.items.contains(where: { $0.key == "text" }), let text = commands["text"] {
                                HStack(spacing: 0) {
                                    tool(item, command: command, layout: layout, width: layout.width(of: item) - 16)
                                    picker([command, text], title: "新建选项", icon: "chevron.down")
                                        .frame(width: 16)
                                }
                            } else {
                                tool(item, command: command, layout: layout, width: layout.width(of: item))
                            }
                        }
                    case .separator: Divider().frame(width: layout.width(of: item, compressed: fitted.compressed), height: 17)
                    case .flexibleSpace: Spacer(minLength: layout.width(of: item, compressed: fitted.compressed))
                    }
                }
                if !fitted.overflow.isEmpty {
                    Menu {
                        ForEach(fitted.overflow) { item in
                            if let key = item.key, let command = commands[key] {
                                menuButton(command)
                            } else if item.kind == .separator {
                                Divider()
                            }
                        }
                    } label: { Label("更多", systemImage: "ellipsis.circle") }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("更多")
                }
                Spacer(minLength: 0)
                Button("自定", systemImage: "slider.horizontal.3") { browser.showingToolbarEditor = true }
                    .buttonStyle(.borderless).fixedSize().help("自定工具栏")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu { Button("自定工具栏…") { browser.showingToolbarEditor = true } }
        }
        .frame(height: 34)
        .padding(.horizontal, 9)
        .onReceive(pasteboardTimer) { _ in
            let change = NSPasteboard.general.changeCount
            if change != pasteboardChange {
                pasteboardChange = change
                FileClipboard.shared.refresh()
            }
        }
    }

    private func menuButton(_ command: FileCommand) -> some View {
        Button(command.menuTitle, systemImage: command.selected ? "checkmark" : command.icon, action: command.perform)
            .disabled(!command.enabled)
            .help(command.detail ?? command.reason ?? "")
    }

    private func picker(_ commands: [FileCommand], title: String, icon: String) -> some View {
        Menu {
            ForEach(Array(commands.enumerated()), id: \.offset) { _, command in menuButton(command) }
        } label: {
            Image(systemName: icon).font(.system(size: 8))
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton)
        .accessibilityLabel(title).help(title)
    }

    private func tool(_ item: ToolbarItem, command: FileCommand, layout: ToolbarLayout, width: CGFloat) -> some View {
        let description = [command.detail, command.reason, command.hint].compactMap { $0 }.joined(separator: "\n")
        return Button(action: command.perform) {
            HStack(spacing: 4) {
                Image(systemName: item.transfer ? (browser.tab.onRight ? "arrow.left" : "arrow.right") : command.icon)
                if layout.style == .labeled || item.transfer { Text(command.title).lineLimit(1).truncationMode(.middle) }
            }
            .font(.caption)
            .frame(width: width, height: 27)
        }
        .buttonStyle(.borderless)
        .disabled(!command.enabled)
        .focused($focused, equals: item.id)
        .background(command.selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .accessibilityLabel(command.title)
        .accessibilityAddTraits(command.selected ? .isSelected : [])
        .accessibilityHint(description)
        .help(description.isEmpty ? command.title : command.title + "\n" + description)
        .overlay(alignment: .bottom) {
            if item.transfer && focused == item.id, let path = command.detail {
                Text(path).font(.caption).padding(5).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                    .fixedSize().offset(y: 24).allowsHitTesting(false)
            }
        }
    }
}
