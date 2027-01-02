import AppKit
import FileCore
import SwiftUI

struct NavigationBar: View {
    @Environment(\.openSettings) private var openSettings
    @Environment(\.appTheme) private var theme
    let browser: Browser
    @State private var editingPath = false
    @State private var hoveringAddress = false
    @State private var hoveringSearch = false
    @State private var addressRequest = 0
    @State private var submission: AddressSubmission?
    @State private var addressError: String?
    @FocusState private var fieldFocus: TextFocus?

    private var pane: Pane { browser.pane }
    private struct AddressSubmission: Equatable {
        let id = UUID()
        let path: String
    }

    var body: some View {
        HStack(spacing: 8) {
            historyButton("后退", icon: "chevron.left", entries: pane.historyBack)
            historyButton("前进", icon: "chevron.right", entries: pane.historyForward)
            Button("向上", systemImage: "arrow.up") { browser.goUp() }
                .labelStyle(.iconOnly).disabled(!browser.canGoUp).help("打开上级目录")
            HStack(spacing: 5) {
                if editingPath {
                    AddressField(path: browser.editableAddress, request: addressRequest, submit: { path in
                        addressError = nil
                        submission = AddressSubmission(path: path)
                    }, dismiss: endAddressEdit)
                    if submission != nil {
                        ProgressView().controlSize(.small).accessibilityLabel("正在查找地址")
                    } else if let addressError {
                        Image(systemName: "exclamationmark.circle")
                            .foregroundStyle(.red).help(addressError).accessibilityLabel(addressError)
                    }
                } else {
                    breadcrumbs
                }
                if hoveringAddress { addressActions }
            }
            .buttonStyle(AddressActionButtonStyle())
            .padding(.leading, 7).padding(.trailing, 3).frame(height: 29)
            .modifier(WorkspaceFieldStyle(focused: editingPath))
            .overlay { AddressHoverRegion { hoveringAddress = $0 } }
            searchBox
        }
        .buttonStyle(AppButtonStyle.borderless)
        .padding(.horizontal, 11).padding(.vertical, 7)
        .onChange(of: browser.focusRevision) { _, _ in
            switch browser.focusTarget {
            case .address: editAddress()
            case .search: endAddressEdit(); focusSearch()
            case .files, .sidebar, .terminal: endAddressEdit(); fieldFocus = nil
            }
        }
        .onChange(of: pane.id) { _, _ in endAddressEdit() }
        .onChange(of: browser.editableAddress) { _, _ in endAddressEdit() }
        .task(id: submission) {
            guard let request = submission, editingPath else { return }
            do {
                try await browser.openAddress(request.path)
                guard !Task.isCancelled, request == submission else { return }
                endAddressEdit()
                browser.focusOrReport(.files)
            } catch let suggestion as RemoteSuggestion {
                guard !Task.isCancelled, request == submission, suggestion.request.current(in: browser) else { return }
                // Presenting the prompt resigns the address field's key window
                // and cancels its SwiftUI task. The request now owns navigation.
                endAddressEdit()
                offerRemoteSetup(suggestion)
            } catch is CancellationError {
                if request == submission { submission = nil }
            } catch {
                guard !Task.isCancelled, request == submission else { return }
                submission = nil
                addressError = error.localizedDescription
            }
        }
    }

    private func offerRemoteSetup(_ suggestion: RemoteSuggestion) {
        let prompt = NSAlert()
        prompt.messageText = suggestion.disabled.isEmpty ? "此地址没有远程映射" : "匹配的远程映射已停用"
        prompt.addButton(withTitle: "取消")
        if suggestion.disabled.isEmpty {
            prompt.addButton(withTitle: "用此地址添加…")
        } else {
            for item in suggestion.disabled {
                let endpoint = suggestion.request.matches[item.connectionID]?.label ?? ""
                prompt.addButton(withTitle: "查看配置 · " + item.name + " · " + endpoint + " · " + item.remoteRoot.absolute)
            }
        }
        let choice = prompt.runModal().rawValue - NSApplication.ModalResponse.alertSecondButtonReturn.rawValue
        guard choice >= 0, suggestion.request.current(in: browser) else { return }
        let setup = browser.library.remoteSetup
        if suggestion.disabled.isEmpty {
            if setup.begin(suggestion.request, in: browser) { openSettings() }
        } else if suggestion.disabled.indices.contains(choice) {
            let mapping = suggestion.disabled[choice]
            if browser.library.remoteMappings.contains(mapping), setup.manage(mapping: mapping.id) { openSettings() }
        }
    }

    private var searchExpanded: Bool {
        !browser.settings.searchFieldCollapses || hoveringSearch || fieldFocus == .search
    }

    @ViewBuilder
    private var addressActions: some View {
        Button("编辑路径", systemImage: "pencil.line") { editAddress() }
            .labelStyle(.iconOnly)
            .help(["编辑路径", browser.settings.shortcut(for: "address").label].filter { !$0.isEmpty }.joined(separator: "  "))
            .disabled(pane.isHome && editingPath)
        Button { browser.copyAddress() } label: {
            AddressCopyIcon(kind: .fullPath).frame(width: 16, height: 16)
        }
        .accessibilityLabel("复制完整地址")
        .help("复制完整地址")
        .disabled(browser.editableAddress.isEmpty)

        Button { browser.copyText(browser.addressLeaf) } label: {
            AddressCopyIcon(kind: .directoryName).frame(width: 16, height: 16)
        }
        .accessibilityLabel("复制末级目录名")
        .help("复制末级目录名")
        .disabled(browser.addressLeaf.isEmpty)
    }

    private var searchBox: some View {
        HStack(spacing: searchExpanded ? 3 : 0) {
            HStack(spacing: 3) {
                Menu {
                    ForEach(SearchScope.allCases) { scope in
                        Button { pane.applySearch(pane.filter, scope: scope) } label: {
                            if pane.scope == scope { Label(scope.rawValue, systemImage: "checkmark") }
                            else { Text(scope.rawValue) }
                        }.disabled(pane.filtersCurrentItemsOnly && scope != .current)
                    }
                    Divider()
                    Button("高级搜索…") { browser.editAdvancedSearch() }.disabled(pane.filtersCurrentItemsOnly)
                } label: {
                    Image(systemName: "line.3.horizontal.decrease").accessibilityLabel("搜索范围")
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
                        .labelStyle(.iconOnly).buttonStyle(AppButtonStyle.plain).help("取消搜索")
                }
                if pane.hasSearch {
                    Button("清除搜索", systemImage: "xmark.circle.fill") { pane.applySearch(""); browser.focusOrReport(.files) }
                        .labelStyle(.iconOnly).buttonStyle(AppButtonStyle.plain).help("清除搜索")
                }
            }
            .frame(width: searchExpanded ? nil : 0)
            .clipped()
            .opacity(searchExpanded ? 1 : 0)
            .allowsHitTesting(searchExpanded)
            .accessibilityHidden(!searchExpanded)
            Button(action: focusSearch) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(pane.hasSearch ? theme.accentColor : theme.buttonColor)
                    .frame(width: 29, height: 29)
                    .contentShape(Rectangle())
            }
            .buttonStyle(AppButtonStyle.plain)
            .accessibilityLabel("搜索")
            .help(["搜索", browser.settings.shortcut(for: "search").label].filter { !$0.isEmpty }.joined(separator: "  "))
        }
        .padding(.leading, searchExpanded ? 7 : 0)
        .frame(width: searchExpanded ? 235 : 29, height: 29, alignment: .trailing)
        .modifier(WorkspaceFieldStyle(focused: fieldFocus == .search))
        .contentShape(Rectangle())
        .onHover { hoveringSearch = $0 }
        .disabled(pane.directory == nil && !pane.filtersCurrentItemsOnly)
    }

    private func focusSearch() {
        guard pane.directory != nil || pane.filtersCurrentItemsOnly else { return }
        fieldFocus = .search
    }

    private var breadcrumbs: some View {
        let path = pane.directory ?? pane.location?.url
        return ScrollView(.horizontal) {
            HStack(spacing: 4) {
                if let remote = pane.remoteLocation {
                    Label((pane.remoteMapping?.name ?? "远程位置") + " · " + remote.path.absolute, systemImage: "network")
                        .help(remote.path.absolute)
                } else if pane.isRecentFiles {
                    Label("最近访问", systemImage: "clock")
                } else if pane.resourceLibraryID != nil {
                    Label(pane.title, systemImage: "books.vertical")
                        .help(path.map { "默认存入 · " + $0.path } ?? "未指定默认存入目录")
                } else if let path {
                    ForEach(Array(browser.breadcrumbSegments(path).enumerated()), id: \.offset) { index, url in
                        if index > 0 { Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.secondary) }
                        Breadcrumb(browser: browser, url: url, root: index == 0)
                    }
                } else { Text("无可用目录").foregroundStyle(.secondary) }
            }
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .highPriorityGesture(TapGesture(count: 2).onEnded { editAddress() })
        .accessibilityLabel("路径")
    }

    private func editAddress() {
        submission = nil
        addressError = nil
        editingPath = true
        fieldFocus = nil
        addressRequest += 1
    }

    private func endAddressEdit() {
        submission = nil
        addressError = nil
        editingPath = false
    }

    private func historyButton(_ title: String, icon: String, entries: [(Int, Pane.HistoryLocation)]) -> some View {
        HistoryButton(title: title, icon: icon, commands: entries.map { entry in
            FileCommand(title: entry.1.title, icon: entry.1.resourceLibraryID == nil ? "folder" : "books.vertical") {
                browser.goHistory(entry.0)
            }
        }).frame(width: 25, height: 26)
    }
}

private struct Breadcrumb: View {
    @Environment(\.workspaceStyle) private var workspaceStyle
    @State private var hovered = false
    let browser: Browser
    let url: URL
    let root: Bool

    var body: some View {
        Button(root ? "/" : url.lastPathComponent) { browser.go(url) }
            .buttonStyle(AppButtonStyle.plain).help(url.path)
            .background {
                if workspaceStyle == .fluent && hovered {
                    RoundedRectangle(cornerRadius: 4).fill(.primary.opacity(0.08))
                        .padding(-3).allowsHitTesting(false)
                }
            }
            .onHover { if workspaceStyle == .fluent { hovered = $0 } }
            .modifier(KeyboardContextMenu { browser.configuredMenu(.breadcrumb, defaults: browser.breadcrumbMenu(url)) })
    }
}

private struct AddressHoverRegion: NSViewRepresentable {
    var onHover: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onHover = onHover
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) { view.onHover = onHover }

    final class TrackingView: NSView {
        var onHover: ((Bool) -> Void)?
        private var hoverArea: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            if let hoverArea { removeTrackingArea(hoverArea) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverArea = area
            super.updateTrackingAreas()
        }

        override func mouseEntered(with event: NSEvent) { onHover?(true) }
        override func mouseExited(with event: NSEvent) { onHover?(false) }
    }
}

private struct AddressCopyIcon: Shape {
    enum Kind { case fullPath, directoryName }

    let kind: Kind

    func path(in rect: CGRect) -> Path {
        let outline = StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round)
        let back = Path { path in
            path.move(to: CGPoint(x: 2.5, y: 16.25))
            path.addLine(to: CGPoint(x: 2.5, y: 4.6))
            path.addCurve(to: CGPoint(x: 4.6, y: 2.5),
                          control1: CGPoint(x: 2.5, y: 3.43), control2: CGPoint(x: 3.43, y: 2.5))
            path.addLine(to: CGPoint(x: 16.25, y: 2.5))
        }
        let front = Path(roundedRect: CGRect(x: 6, y: 6, width: 15.5, height: 15.5), cornerRadius: 2.1)
        var icon = back.strokedPath(outline)
        icon.addPath(front.strokedPath(outline))

        let dotPositions: [CGFloat] = kind == .fullPath ? [9.25, 12.8] : [11]
        for x in dotPositions {
            icon.addEllipse(in: CGRect(x: x - 1.12, y: 14.63, width: 2.24, height: 2.24))
        }
        let slashX: CGFloat = kind == .fullPath ? 15.35 : 13.9
        let slash = Path { path in
            path.move(to: CGPoint(x: slashX, y: 16.35))
            path.addLine(to: CGPoint(x: slashX + 3.2, y: 10.45))
        }
        icon.addPath(slash.strokedPath(StrokeStyle(lineWidth: 1.55, lineCap: .round)))

        let scale = min(rect.width, rect.height) / 24
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                          tx: rect.midX - 12 * scale, ty: rect.midY - 12 * scale)
        return icon.applying(transform)
    }
}

private struct AddressActionButtonStyle: ButtonStyle {
    @Environment(\.appTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let highlighted = isEnabled && hovering
        let pressed = isEnabled && configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: 5)
        let backgroundOpacity = pressed ? 0.18 : highlighted ? 0.10 : 0

        configuration.label
            .foregroundStyle(theme.buttonColor)
            .opacity(isEnabled ? 1 : 0.45)
            .frame(width: 24, height: 24)
            .background(theme.buttonColor.opacity(backgroundOpacity), in: shape)
            .overlay {
                shape.strokeBorder(theme.borderColor)
                    .opacity(highlighted || pressed ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .offset(y: highlighted && !pressed && !reduceMotion ? -1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: highlighted)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

extension Browser {
    func breadcrumbMenu(_ url: URL) -> MenuParts {
        let reference = FileReference(url, follow: true)
        return MenuParts(primary: [
            FileCommand(title: "复制此级路径", icon: "link", key: "path") { self.copyPaths([url]) },
            FileCommand(title: "在新标签打开", icon: "plus.square", key: "newTab") { self.openTab(LocationReference(url)) }
        ].map { $0.validating([reference]) }, more: [terminalCommand(url).validating([reference])])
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
    @Environment(\.appTheme) private var theme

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
        button.contentTintColor = theme.palette?.buttonText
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
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = "输入路径"
        field.setAccessibilityLabel("地址栏")
        field.delegate = context.coordinator
        field.lostWindowFocus = { [weak coordinator = context.coordinator] in coordinator?.source.dismiss() }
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
                control.window?.makeFirstResponder(nil)
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            source.dismiss()
        }
    }

    private final class Field: NSTextField {
        var lostWindowFocus: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus),
                                                       name: NSWindow.didResignKeyNotification, object: window)
            }
        }

        @objc private func windowLostFocus() { lostWindowFocus?() }
    }
}

/// The editor samples the view once when presented. Resizing only changes
/// the view's bounds and never publishes geometry into the browser.
private struct ToolbarMeasure: NSViewRepresentable {
    let browser: Browser
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        browser.toolbarMeasure = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

struct CommandBar: View {
    let browser: Browser

    var body: some View {
        let layout = browser.library.effectiveToolbar(workspaceID: browser.workspaceID)
        GeometryReader { geometry in
            ToolbarControls(browser: browser, layout: layout,
                            fitted: layout.fitted(to: geometry.size.width, split: browser.tab.split))
                .background(ToolbarMeasure(browser: browser))
        }
        .frame(height: 46)
        .padding(.horizontal, 9)
    }
}

private struct ToolbarControls: View {
    @Environment(\.workspaceStyle) private var workspaceStyle
    let browser: Browser
    let layout: ToolbarLayout
    let fitted: ToolbarLayout.Fit

    var body: some View {
        let commands = browser.toolbarCommands(for: layout)
        HStack(spacing: 4) {
            ForEach(fitted.visible) { item in
                switch item.kind {
                case .command:
                    if let group = item.key.flatMap(ToolbarLayoutGroup.init(rawValue:)) {
                        ToolbarLayoutButtons(group: group, style: layout.style, commands: commands, browser: browser)
                    } else if let key = item.key, let command = commands[key] {
                        let width = layout.width(of: item)
                        if key == "folder", let text = commands["text"] {
                            HStack(spacing: 0) {
                                tool(item, command: command, width: width - ToolbarLayout.newMenuWidth)
                                newOptions([command, text])
                            }
                        } else {
                            tool(item, command: command, width: width)
                        }
                    }
                case .separator:
                    Divider().opacity(workspaceStyle == .fluent ? 0.32 : 0.5).frame(height: workspaceStyle == .fluent ? 20 : 24)
                        .frame(width: layout.width(of: item, compressed: fitted.compressed))
                case .flexibleSpace:
                    Spacer(minLength: layout.width(of: item, compressed: fitted.compressed))
                }
            }
            if !fitted.overflow.isEmpty {
                ToolbarMenuButton(title: "更多", icon: "ellipsis.circle", width: 44, help: "更多工具栏命令") {
                    let menu = NSMenu()
                    menu.autoenablesItems = false
                    for entry in fitted.menu {
                        switch entry {
                        case .heading(let title):
                            let heading = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                            heading.isEnabled = false
                            menu.addItem(heading)
                        case .command(let key):
                            if let command = commands[key] { menu.addItem(ActionMenuItem(command)) }
                        case .separator: menu.addItem(.separator())
                        }
                    }
                    return menu
                }
            }
            Spacer(minLength: 0)
            Button {
                browser.showingToolbarEditor = true
            } label: {
                ToolbarButtonLabel(title: "自定义", icon: "slider.horizontal.3", width: 44)
                    .modifier(ToolbarHover())
            }
            .buttonStyle(AppButtonStyle.plain)
            .accessibilityLabel("自定工具栏").help("自定工具栏")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .contextMenu {
            Button("自定工具栏…", systemImage: "slider.horizontal.3") { browser.showingToolbarEditor = true }
                .labelStyle(.titleAndIcon)
        }
    }

    private func newOptions(_ commands: [FileCommand]) -> some View {
        ToolbarMenuButton(title: "选项", icon: "chevron.down", width: ToolbarLayout.newMenuWidth, help: "新建目录或文件") {
            commandMenu(commands)
        }
    }

    private func tool(_ item: ToolbarItem, command: FileCommand, width: CGFloat) -> some View {
        let title = toolbarButtonTitle(item.key, commandTitle: command.title)
        let icon = item.transfer ? (browser.tab.onRight ? "arrow.left" : "arrow.right") : command.icon
        let shortcut = item.key.map { browser.settings.shortcut(for: $0).label }
        let description = [command.title, command.detail, command.reason, shortcut]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")

        return ToolbarActionButton(browser: browser, key: item.key, title: title, icon: icon, width: width,
                                   enabled: command.enabled, selected: command.selected,
                                   label: command.title, help: description)
    }
}

// A directory change creates new command closures. Give SwiftUI only the
// values each button displays, and resolve its target at the time of the click.
private struct ToolbarActionButton: View {
    let browser: Browser?
    let key: String?
    let title: String
    let icon: String
    let width: CGFloat
    let enabled: Bool
    let selected: Bool
    let label: String
    let help: String

    var body: some View {
        Button {
            if let key { browser?.performToolbarCommand(key) }
        } label: {
            ToolbarButtonLabel(title: title, icon: icon, width: width)
                .modifier(ToolbarHover(selected: selected))
        }
        .buttonStyle(AppButtonStyle.plain)
        .disabled(browser == nil || !enabled)
        .opacity(enabled ? 1 : 0.52)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(help)
    }
}

struct ToolbarLayoutButtons: View {
    @Environment(\.workspaceStyle) private var workspaceStyle
    @Environment(\.appTheme) private var theme
    let group: ToolbarLayoutGroup
    let style: ToolbarLayout.Style
    let commands: [String: FileCommand]
    var browser: Browser?

    var body: some View {
        HStack(spacing: ToolbarLayoutGroup.spacing) {
            VStack(spacing: 1) {
                ForEach(Array(group.title).map(String.init), id: \.self) { Text($0) }
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: ToolbarLayoutGroup.labelWidth)
            .accessibilityHidden(true)
            ForEach(group.keys, id: \.self) { key in
                let command = commands[key]
                let title = toolbarButtonTitle(key, commandTitle: command?.title ?? toolbarCommandName(key))
                let enabled = command?.enabled ?? true
                let label = group.name + " · " + title
                let hint = [label, command?.reason, command?.hint].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
                ToolbarActionButton(browser: browser, key: key, title: title, icon: toolbarCommandIcon(key),
                                    width: group.buttonWidth(for: key, style: style), enabled: enabled,
                                    selected: command?.selected == true, label: label, help: hint)
            }
        }
        .frame(width: group.width(style: style))
        .background {
            if workspaceStyle == .fluent {
                RoundedRectangle(cornerRadius: 6).fill(theme.surfaceColor.opacity(0.5))
                    .padding(.leading, ToolbarLayoutGroup.labelWidth + ToolbarLayoutGroup.spacing)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(group.name)
    }
}

private struct ToolbarMenuButton: View {
    let title: String
    let icon: String
    let width: CGFloat
    let help: String
    let makeMenu: () -> NSMenu
    @State private var anchor = NSView()

    var body: some View {
        Button {
            guard anchor.window != nil else { return }
            makeMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: -2), in: anchor)
        } label: {
            ToolbarButtonLabel(title: title, icon: icon, width: width)
                .modifier(ToolbarHover())
        }
        .buttonStyle(AppButtonStyle.plain)
        .accessibilityLabel(title)
        .help(help)
        .background(Anchor(view: anchor))
    }

    private struct Anchor: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }
}

struct ToolbarButtonLabel: View {
    static let height: CGFloat = 37

    let title: String
    let icon: String
    let width: CGFloat

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .frame(height: 15)
            Text(title)
                .font(.system(size: 10))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 2)
        .frame(width: width, height: Self.height)
    }
}

private struct ToolbarHover: ViewModifier {
    @Environment(\.workspaceStyle) private var workspaceStyle
    @Environment(\.appTheme) private var theme
    @State private var hovered = false
    var selected = false

    func body(content: Content) -> some View {
        content
            .background {
                if workspaceStyle == .fluent {
                    FluentModeBackground(selected: selected, hovered: hovered, markerWidth: 20)
                } else {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(selected ? theme.selectionColor() : hovered ? theme.buttonColor.opacity(0.08) : .clear)
                }
            }
            .overlay {
                if workspaceStyle == .macOS && hovered {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(theme.borderColor)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}
