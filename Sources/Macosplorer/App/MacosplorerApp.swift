import AppKit
import FileCore
import SwiftUI

@main
struct MacosplorerApp: App {
    var body: some Scene {
        WindowGroup("Macosplorer", id: "browser", for: UUID.self) { $movedTab in
            Workspace(movedTab: movedTab)
        }
            .defaultSize(width: 1140, height: 720)
            .commands { BrowserMenus() }
        Settings { PreferencesView() }
    }
}

struct BrowserFocusKey: FocusedValueKey { typealias Value = Browser }
extension FocusedValues {
    var browser: Browser? {
        get { self[BrowserFocusKey.self] }
        set { self[BrowserFocusKey.self] = newValue }
    }
}

extension Browser {
    private static var pendingWindowTabs: [UUID: (tab: BrowserTab, source: Browser)] = [:]

    func duplicateTab(_ source: BrowserTab) {
        let tab = restoredTab(snapshot(source))
        tabs.append(tab)
        activateTab(tab)
    }

    func moveTab(_ tab: BrowserTab, open: OpenWindowAction) {
        guard Self.pendingWindowTabs[tab.id] == nil else { return }
        Self.pendingWindowTabs[tab.id] = (tab, self)
        open(id: "browser", value: tab.id)
    }

    func tabCommands(_ tab: BrowserTab, open: OpenWindowAction?) -> MenuParts {
        MenuParts(primary: [
            FileCommand(title: "复制标签", icon: "plus.square.on.square", key: "duplicateTab") { self.duplicateTab(tab) },
            FileCommand(title: "移动到新窗口", icon: "macwindow", key: "windowTab",
                        reason: open == nil ? "没有可用的窗口入口" : nil) {
                if let open { self.moveTab(tab, open: open) }
            },
            FileCommand(title: "关闭其他标签", icon: "xmark", key: "closeOthers",
                        reason: tabs.count == 1 ? "没有其他标签" : nil) {
                for other in self.tabs where other.id != tab.id { self.closeTab(other) }
            },
            FileCommand(title: "关闭标签", icon: "xmark.square", hint: "⇧⌘W", key: "closeTab") { self.closeTab(tab) }
        ])
    }

    func acceptMovedTab(_ id: UUID?) {
        guard let id, let pending = Self.pendingWindowTabs.removeValue(forKey: id),
              pending.source.tabs.contains(where: { $0.id == id }) else { return }
        pending.source.closeTab(pending.tab)
        tabs = [pending.tab]
        activateTab(pending.tab)
    }

    func snapshot(_ tab: BrowserTab) -> TabSnapshot {
        TabSnapshot(left: tab.left.location, right: tab.right?.location, split: tab.split, onRight: tab.onRight,
                    leftView: tab.left.viewSnapshot, rightView: tab.right?.viewSnapshot,
                    leftLibrary: tab.left.resourceLibraryID, rightLibrary: tab.right?.resourceLibraryID,
                    leftRemote: tab.left.remoteLocation, rightRemote: tab.right?.remoteLocation)
    }

    func restoredTab(_ snapshot: TabSnapshot) -> BrowserTab {
        let tab = BrowserTab(snapshot.left, hidden: settings.hidden)
        if let id = snapshot.leftLibrary { tab.left.navigate(toLibrary: id) }
        if let remote = snapshot.leftRemote { tab.left.navigate(remote: remote) }
        if let view = snapshot.leftView { tab.left.restoreView(view) }
        if snapshot.split {
            tab.split = true
            tab.onRight = snapshot.onRight
            let right = Pane(location: snapshot.right, showHidden: settings.hidden)
            if let id = snapshot.rightLibrary { right.navigate(toLibrary: id) }
            if let remote = snapshot.rightRemote { right.navigate(remote: remote) }
            if let view = snapshot.rightView { right.restoreView(view) }
            tab.right = right
        }
        return tab
    }
}

struct BrowserMenus: Commands {
    @FocusedValue(\.browser) private var browser
    private let library = Library.shared
    private let operations = OperationCenter.shared

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button("自定工具栏…") { browser?.showingToolbarEditor = true }.disabled(browser == nil)
        }
        CommandGroup(before: .help) {
            let shortcut = library.settings.actionSearchShortcut ?? .commandShiftP
            Button("查找操作…") { browser?.showingActionSearch = true }
                .keyboardShortcut("p", modifiers: shortcut.modifiers).disabled(browser == nil)
        }
        CommandGroup(after: .newItem) {
            Button("新建标签") { browser?.newTab() }.keyboardShortcut("t").disabled(browser == nil)
            Button("关闭标签") { if let browser { browser.closeTab(browser.tab) } }
                .keyboardShortcut("w", modifiers: [.command, .shift]).disabled(browser == nil)
            Divider()
            Button("新建资料库…") { browser?.editResourceLibrary() }.disabled(browser == nil)
            Button("工作区…") { browser?.showingWorkspaces = true }.disabled(browser == nil)
            if let browser, !library.namedWorkspaces.isEmpty {
                Menu("打开工作区") {
                    ForEach(library.namedWorkspaces) { workspace in
                        Button(workspace.name) { browser.openWorkspace(workspace) }
                    }
                }
            }
        }
        CommandGroup(after: .undoRedo) {
            Button(operations.undoAction?.title ?? "撤销文件操作") { operations.undo() }
                .keyboardShortcut("z", modifiers: [.command, .option])
                .disabled(operations.undoAction == nil || operations.running || operations.undoing)
            if let browser { button(browser.selectByConditionCommand()) }
        }
        CommandMenu("文件操作") {
            if let browser {
                let pane = browser.pane
                let entries = pane.selected
                Button("打开    \(library.settings.keys.openHint)") { browser.open(entries) }.disabled(entries.isEmpty)
                button(browser.previewCommand(entries))
                button(browser.renameCommand(entries, pane: pane))
                Divider()
                button(browser.createCommand(pane.directory, folder: true)).keyboardShortcut("n", modifiers: [.command, .shift])
                button(browser.createCommand(pane.directory, folder: false))
                Divider()
                button(browser.copyCommand(entries))
                button(browser.copyCommand(entries, cut: true, showsSource: pane.showsSource))
                button(browser.pasteCommand(pane.directory))
                button(browser.stackCommand(entries))
                button(browser.archiveCommand(entries, in: pane))
                button(browser.archiveCommand(entries, in: pane, extracting: true))
                button(browser.shareCommand(entries))
                Menu("位置") {
                    button(browser.selectedPathsCommand(entries, directory: pane.directory))
                    button(browser.informationCommand(entries))
                }
                Divider()
                button(browser.transferCommand(.copy, pane: pane, entries: entries)).keyboardShortcut("c", modifiers: [.command, .option])
                button(browser.transferCommand(.move, pane: pane, entries: entries)).keyboardShortcut("m", modifiers: [.command, .option])
                button(browser.compareCommand())
                button(browser.directorySyncCommand())
                button(browser.diskSurveyCommand())
                Menu("开发者工具") {
                    button(browser.gitStatusCommand())
                    button(browser.externalDiffCommand())
                    button(browser.checksumCommand())
                }
                Menu("远程动作") {
                    ForEach(library.remoteActions) { action in
                        Button(action.name) { browser.remoteActionPreview = action }
                    }
                    if !library.remoteActions.isEmpty { Divider() }
                    Button("管理远程动作…") { browser.showingRemoteActions = true }
                }
                Divider()
                button(browser.trashCommand(entries))
            }
        }
        CommandMenu("视图") {
            if let browser {
                let pane = browser.pane
                Button("详情列表") { pane.viewMode = .details; browser.focusOrReport(.files) }.keyboardShortcut("1")
                Button("图标视图") { pane.viewMode = .icons; browser.focusOrReport(.files) }.keyboardShortcut("2")
                Button("分栏视图") { pane.viewMode = .columns; browser.focusOrReport(.files) }.keyboardShortcut("3")
                Divider()
                Toggle("显示隐藏项", isOn: Binding(get: { library.settings.hidden }, set: { library.settings.hidden = $0 }))
                    .keyboardShortcut(".", modifiers: [.command, .shift])
                Toggle("显示扩展名", isOn: Binding(get: { library.settings.extensions }, set: { library.settings.extensions = $0 }))
                Toggle("项目复选框", isOn: Binding(get: { library.settings.checkboxes }, set: { library.settings.checkboxes = $0 }))
                Divider()
                Button(browser.tab.split ? "关闭双窗格" : "打开双窗格") { browser.toggleSplit() }.keyboardShortcut("d", modifiers: [.command, .shift])
                Button("切换活动窗格") { browser.switchPane() }.keyboardShortcut(.tab, modifiers: [.option]).disabled(!browser.tab.split)
                Button("显示暂存区") { browser.toggleStack() }
                Toggle("检查器", isOn: Binding(get: { browser.moduleInspectorVisible }, set: { _ in browser.inspectorCommand().perform() }))
                    .keyboardShortcut("i", modifiers: [.command, .option])
                let shortcut = library.settings.terminalShortcut
                button(browser.terminalCommand(pane.directory, targeted: false))
                    .keyboardShortcut(KeyEquivalent(shortcut.key.first ?? "t"), modifiers: shortcut.swiftUIFlags)
                Button("任务中心") { browser.showingTasks = true }
                Button("自定右键菜单…") { browser.customizeMenu(.file) }
                Button("工作区模块布局…") { browser.editingWorkspaceModules = true }
                if browser.workspaceModules.placement(of: .preview) != .none {
                    Toggle("显示预览模块", isOn: Binding(get: { browser.isWorkspaceModuleVisible(.preview) }, set: { on in
                        if on { browser.hiddenWorkspaceModules.remove(.preview) }
                        else { browser.hideWorkspaceModule(.preview) }
                    }))
                }
            }
        }
        CommandMenu("前往") {
            if let browser {
                Button("主页") { browser.navigate(nil) }
                Button("后退") { if let index = browser.pane.historyBack.first?.0 { browser.goHistory(index) } }
                    .keyboardShortcut("[").disabled(!browser.pane.canBack)
                Button("前进") { if let index = browser.pane.historyForward.first?.0 { browser.goHistory(index) } }
                    .keyboardShortcut("]").disabled(!browser.pane.canForward)
                Button("向上") { browser.goUp() }.disabled(!browser.canGoUp)
                Button("编辑地址    \(library.settings.keys.addressHint)") { browser.focus(.address) }
                Button("搜索当前目录") { browser.focus(.search) }.keyboardShortcut("f")
                    .disabled(browser.pane.directory == nil && browser.pane.resourceLibraryID == nil)
                Button("高级搜索…") { browser.editAdvancedSearch() }
                    .disabled(browser.pane.directory == nil || browser.pane.resourceLibraryID != nil)
                button(browser.pairRemoteCommand())
                button(browser.systemTerminalCommand(browser.pane.directory))
                Button("聚焦侧栏") { browser.focus(.sidebar) }.keyboardShortcut("l", modifiers: [.control, .option])
                Button("聚焦文件列表") { browser.focusOrReport(.files) }.keyboardShortcut("l", modifiers: [.command, .option])
                Button("上一个标签") { browser.cycleTab(-1) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
                Button("下一个标签") { browser.cycleTab(1) }.keyboardShortcut(.tab, modifiers: [.control])
            }
        }
    }

    private func button(_ command: FileCommand) -> some View {
        Button(command.title + (command.hint.isEmpty ? "" : "    \(command.hint)"), action: command.perform)
            .disabled(!command.enabled)
    }
}

extension TerminalShortcut {
    var swiftUIFlags: EventModifiers {
        switch self {
        case .grave: .control
        case .t: [.control, .option]
        case .j: [.command, .shift]
        }
    }
}

struct PreferencesView: View {
    @Bindable private var library = Library.shared
    @State private var editingMenu = false
    @State private var editingToolbar = false

    var body: some View {
        TabView(selection: $library.preferencesSection) {
            general.tabItem { Label("通用", systemImage: "gearshape") }.tag(PreferencesSection.general)
            RemotePreferences().tabItem { Label("远程位置", systemImage: "network") }.tag(PreferencesSection.remote)
        }.frame(width: 740, height: 620)
    }

    private var general: some View {
        Form {
            Picker("启动位置", selection: $library.settings.startup) {
                ForEach(Startup.allCases) { Text($0.rawValue).tag($0) }
            }
            if library.settings.startup == .folder {
                LabeledContent("指定目录") {
                    Button(library.settings.startupFolder?.url.path ?? "个人目录 · 选择…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.directoryURL = library.settings.startupFolder?.url ?? FileManager.default.homeDirectoryForCurrentUser
                        if panel.runModal() == .OK, let url = panel.url { library.settings.startupFolder = LocationReference(url) }
                    }
                }
            }
            Picker("文件列表键位", selection: $library.settings.keys) {
                ForEach(KeyPreset.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("显示终端快捷键", selection: $library.settings.terminalShortcut) {
                ForEach(TerminalShortcut.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("查找操作快捷键", selection: Binding(get: { library.settings.actionSearchShortcut ?? .commandShiftP },
                                                      set: { library.settings.actionSearchShortcut = $0 })) {
                ForEach(ActionSearchShortcut.allCases) { Text($0.rawValue).tag($0) }
            }
            Toggle("显示隐藏项", isOn: $library.settings.hidden)
            Toggle("显示扩展名", isOn: $library.settings.extensions)
            Toggle("项目复选框", isOn: $library.settings.checkboxes)
            Section("菜单与工具栏") {
                Button("右键菜单…") { editingMenu = true }
                Button("工具栏…") { editingToolbar = true }
            }
            Section("开发者工具") { ExternalDiffToolPicker() }
        }
        .sheet(isPresented: $editingToolbar) { ToolbarEditor(browser: nil) }
        .sheet(isPresented: $editingMenu) { MenuEditor(workspaceID: nil, request: nil) }
        .formStyle(.grouped)
    }
}
