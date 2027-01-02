import AppKit
import CoreServices
import FileCore
import SwiftUI
import ServiceManagement

@main
struct SugarBarnApp: App {
    // Older versions saved a window group under the identifier "browser".
    static let browserWindowID = "workspace"

    @NSApplicationDelegateAdaptor(SugarBarnAppDelegate.self) private var appDelegate
    @Bindable private var library = Library.shared

    var body: some Scene {
        Window("SugarBarn", id: Self.browserWindowID) {
            Workspace()
                .appTheme(library.settings.selectedTheme)
                .environment(\.workspaceStyle, library.settings.selectedWorkspaceStyle)
        }
            // FileBrowserRequests selects the browser window for system open requests.
            .handlesExternalEvents(matching: [])
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 1140, height: 720)
            .commands { BrowserMenus() }
        Settings {
            PreferencesView()
                .appTheme(library.settings.selectedTheme)
                .environment(\.workspaceStyle, library.settings.selectedWorkspaceStyle)
        }
    }
}

@MainActor
final class SugarBarnAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSAppleEventManager.shared().setEventHandler(
            FileBrowserRequests.shared, andSelector: #selector(FileBrowserRequests.reveal(_:reply:)),
            forEventClass: AEEventClass(kAEMiscStandards), andEventID: AEEventID(kAEMakeObjectsVisible)
        )
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        FileBrowserRequests.shared.enqueue(urls)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Library.shared.settings.selectedAppIcon.apply()
        Library.shared.settings.selectedTheme.applyAppearance()
        FileClipboard.shared.monitorForeground(NSApp.isActive)
        ClipboardHotKey.shared.start(using: Library.shared.settings.shortcut(for: ClipboardHotKey.action))
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        FileClipboard.shared.monitorForeground(true)
    }

    func applicationDidResignActive(_ notification: Notification) {
        FileClipboard.shared.monitorForeground(false)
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
    func duplicateTab(_ source: BrowserTab) {
        let tab = restoredTab(snapshot(source))
        tab.left.useGlobalSort()
        tab.right?.useGlobalSort()
        tabs.append(tab)
        activateTab(tab)
    }

    func tabCommands(_ tab: BrowserTab) -> MenuParts {
        let pane = tab.left
        let path = pane.remoteLocation?.path.absolute ?? pane.directory?.path ?? pane.location?.url.path
        var rename: FileCommand
        if let url = pane.directory, pane.resourceLibraryID == nil, url.path != "/",
           (try? url.resourceValues(forKeys: [.isVolumeKey]))?.isVolume == false,
           let entry = try? FileEntry(url), entry.browsable {
            let reference = FileReference(entry.url)
            rename = renameCommand([entry], pane: pane, inline: false, reference: reference).validating([reference])
            rename.hint = ""
        } else {
            rename = FileCommand(title: "重命名", icon: "pencil", key: "rename", reason: "当前标签没有可重命名的本地文件夹") {}
        }
        return MenuParts(primary: [
            FileCommand(title: "复制名称", icon: "textformat", key: "copyName") { self.copyText(tab.label) },
            FileCommand(title: "复制路径", icon: "link", key: "path", reason: path == nil ? "当前标签没有目录路径" : nil) {
                if let path { self.copyText(path) }
            },
            rename
        ] + tabManagementCommands(tab))
    }

    func tabManagementCommands(_ tab: BrowserTab) -> [FileCommand] {
        [
            FileCommand(title: "复制标签", icon: "plus.square.on.square", key: "duplicateTab") { self.duplicateTab(tab) },
            FileCommand(title: "关闭其他标签", icon: "xmark", key: "closeOthers",
                        reason: tabs.count == 1 ? "没有其他标签" : nil) {
                for other in self.tabs where other.id != tab.id { self.closeTab(other) }
            },
            FileCommand(title: "关闭标签", icon: "xmark.square", hint: "⇧⌘W", key: "closeTab") { self.closeTab(tab) }
        ]
    }

    func snapshot(_ tab: BrowserTab) -> TabSnapshot {
        TabSnapshot(left: tab.left.location, right: tab.right?.location, split: tab.split, onRight: tab.onRight,
                    leftView: tab.left.viewSnapshot, rightView: tab.right?.viewSnapshot,
                    leftLibrary: tab.left.resourceLibraryID, rightLibrary: tab.right?.resourceLibraryID,
                    leftRemote: tab.left.remoteLocation, rightRemote: tab.right?.remoteLocation,
                    leftRecentFiles: tab.left.isRecentFiles ? true : nil,
                    rightRecentFiles: tab.right?.isRecentFiles == true ? true : nil,
                    leftBrowseRoot: tab.left.currentHistoryLocation.browseRoot,
                    rightBrowseRoot: tab.right?.currentHistoryLocation.browseRoot)
    }

    func restoredTab(_ snapshot: TabSnapshot) -> BrowserTab {
        func initialLocation(_ local: LocationReference?, library: UUID?, remote: RemoteLocation?, recent: Bool?,
                             browseRoot: LocationReference?) -> Pane.HistoryLocation {
            if let remote { return Pane.HistoryLocation(remote: remote) }
            if let library { return Pane.HistoryLocation(resourceLibraryID: library) }
            if recent == true { return Pane.HistoryLocation(recentFiles: true) }
            return Pane.HistoryLocation(location: local ?? defaultLocation, browseRoot: browseRoot)
        }

        let left = initialLocation(snapshot.left, library: snapshot.leftLibrary,
                                   remote: snapshot.leftRemote, recent: snapshot.leftRecentFiles, browseRoot: snapshot.leftBrowseRoot)
        let tab = BrowserTab(initial: left, hidden: settings.hidden, observing: false)
        if let view = snapshot.leftView { tab.left.restoreView(view) }
        if snapshot.split {
            tab.split = true
            tab.onRight = snapshot.onRight
            let initial = initialLocation(snapshot.right, library: snapshot.rightLibrary,
                                          remote: snapshot.rightRemote, recent: snapshot.rightRecentFiles, browseRoot: snapshot.rightBrowseRoot)
            let right = Pane(initial: initial, showHidden: settings.hidden, observing: false)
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
        commands(for: browser)
    }

    @CommandsBuilder
    func commands(for browser: Browser?) -> some Commands {
        CommandGroup(after: .toolbar) {
            Button(menuTitle("自定工具栏…", shortcut: "editToolbar")) { browser?.showingToolbarEditor = true }.disabled(browser == nil)
        }
        CommandGroup(before: .help) {
            Button(menuTitle("查找操作…", shortcut: "actionSearch")) { browser?.showingActionSearch = true }
                .disabled(browser == nil)
        }
        CommandGroup(after: .newItem) {
            Button(menuTitle("新建标签", shortcut: "newTab")) { browser?.newTab() }.disabled(browser == nil)
            Button(menuTitle("关闭标签", shortcut: "closeTab")) { if let browser { browser.closeTab(browser.tab) } }
                .disabled(browser == nil)
            Divider()
            Button(menuTitle("新建资料库…", shortcut: "newLibrary")) { browser?.editResourceLibrary() }.disabled(browser == nil)
            Button(menuTitle("工作区…", shortcut: "workspaces")) { browser?.showingWorkspaces = true }.disabled(browser == nil)
            if let browser, !library.namedWorkspaces.isEmpty {
                Menu("打开工作区") {
                    ForEach(library.namedWorkspaces) { workspace in
                        Button(menuTitle(workspace.name, shortcut: "workspace.\(workspace.id)")) { browser.openWorkspace(workspace) }
                    }
                }
            }
        }
        CommandGroup(after: .undoRedo) {
            Button(menuTitle(operations.undoAction?.title ?? "撤销文件操作", shortcut: "undo")) { operations.undo() }

                .disabled(operations.undoAction == nil || operations.running || operations.undoing)
            if let browser { button(browser.selectByConditionCommand(), shortcut: "conditionalSelect") }
        }
        CommandMenu("文件操作") {
            if let browser {
                Button(menuTitle("打开", shortcut: "open")) { browser.open(browser.pane.selected) }.disabled(browser.pane.selected.isEmpty)
                button(browser.previewCommand(browser.pane.selected))
                button(browser.renameCommand(browser.pane.selected, pane: browser.pane))
                Divider()
                button(browser.createCommand(browser.pane.directory, folder: true))
                button(browser.createCommand(browser.pane.directory, folder: false))
                Divider()
                button(browser.copyCommand(browser.pane.selected))
                button(browser.copyCommand(browser.pane.selected, cut: true, showsSource: browser.pane.showsSource))
                button(browser.pasteCommand(browser.pane.directory))
                button(browser.stackCommand(browser.pane.selected))
                button(browser.archiveCommand(browser.pane.selected, in: browser.pane))
                button(browser.archiveCommand(browser.pane.selected, in: browser.pane, extracting: true))
                button(browser.shareCommand(browser.pane.selected))
                Menu("位置") {
                    button(browser.selectedPathsCommand(browser.pane.selected, directory: browser.pane.directory), shortcut: "path")
                    button(browser.informationCommand(browser.pane.selected), shortcut: "info")
                }
                Divider()
                button(browser.transferCommand(.copy, pane: browser.pane, entries: browser.pane.selected))
                button(browser.transferCommand(.move, pane: browser.pane, entries: browser.pane.selected))
                button(browser.compareCommand(), shortcut: "compare")
                button(browser.directorySyncCommand(), shortcut: "directorySync")
                button(browser.diskSurveyCommand(), shortcut: "diskSurvey")
                Menu("开发者工具") {
                    button(browser.gitStatusCommand(), shortcut: "gitStatus")
                    button(browser.externalDiffCommand(), shortcut: "externalDiff")
                    button(browser.checksumCommand(), shortcut: "checksum")
                }
                Menu("远程动作") {
                    ForEach(library.remoteActions) { action in
                        Button(menuTitle(action.name, shortcut: "remoteAction.\(action.id)")) { browser.remoteActionPreview = action }
                    }
                    if !library.remoteActions.isEmpty { Divider() }
                    Button(menuTitle("管理远程动作…", shortcut: "manageRemoteActions")) { browser.showingRemoteActions = true }
                }
                Divider()
                button(browser.trashCommand(browser.pane.selected))
            }
        }
        CommandMenu("视图") {
            if let browser {
                let pane = browser.pane
                Menu("窗口布局") {
                    ForEach(PaneViewMode.allCases) { mode in
                        button(browser.browseModeCommand(mode, key: mode.commandKey), shortcut: mode.commandKey)
                    }
                }
                Menu("列表布局") {
                    ForEach(FileListLayout.allCases) { layout in
                        button(browser.listLayoutCommand(layout), shortcut: layout.commandKey)
                    }
                }
                .disabled(!pane.canChooseListLayout)
                Divider()
                Toggle(menuTitle("显示隐藏项", shortcut: "hidden"), isOn: Binding(get: { library.settings.hidden }, set: { library.settings.hidden = $0 }))

                Toggle(menuTitle("显示扩展名", shortcut: "extensions"), isOn: Binding(get: { library.settings.extensions }, set: { library.settings.extensions = $0 }))
                Toggle(menuTitle("项目复选框", shortcut: "checkboxes"), isOn: Binding(get: { library.settings.checkboxes }, set: { library.settings.checkboxes = $0 }))
                Divider()
                Button(menuTitle(browser.tab.split ? "关闭双窗格" : "打开双窗格", shortcut: "split")) { browser.toggleSplit() }
                Button(menuTitle("切换活动窗格", shortcut: "switchPane")) { browser.switchPane() }.disabled(!browser.tab.split)
                Button(menuTitle("显示暂存区", shortcut: "stack")) { browser.toggleStack() }
                Toggle(menuTitle("检查器", shortcut: "inspector"), isOn: Binding(get: { browser.moduleInspectorVisible }, set: { _ in browser.inspectorCommand().perform() }))

                button(browser.terminalCommand(browser.pane.directory, targeted: false))

                Button(menuTitle("任务中心", shortcut: "tasks")) { browser.showingTasks = true }
                Button(menuTitle("自定右键菜单…", shortcut: "editMenus")) { browser.customizeMenu(.file) }
                Button(menuTitle("工作区模块布局…", shortcut: "workspaceModules")) { browser.editingWorkspaceModules = true }
                if browser.workspaceModules.placement(of: .preview) != .none {
                    Toggle(menuTitle("显示预览模块", shortcut: "previewModule"), isOn: Binding(get: { browser.isWorkspaceModuleVisible(.preview) }, set: { on in
                        if on { browser.hiddenWorkspaceModules.remove(.preview) }
                        else { browser.hideWorkspaceModule(.preview) }
                    }))
                }
            }
        }
        CommandMenu("工具") {
            Button(menuTitle("剪贴板历史", shortcut: ClipboardHotKey.action)) { ClipboardHotKey.shared.show() }
        }
        CommandMenu("前往") {
            if let browser {
                Button(menuTitle("最近访问", shortcut: "recentFiles")) { browser.showRecentFiles() }
                Button(menuTitle("后退", shortcut: "back")) { browser.stepHistory(backward: true) }
                    .disabled(!browser.pane.canBack)
                Button(menuTitle("前进", shortcut: "forward")) { browser.stepHistory(backward: false) }
                    .disabled(!browser.pane.canForward)
                Button(menuTitle("向上", shortcut: "parent")) { browser.goUp() }.disabled(!browser.canGoUp)
                Button(menuTitle("编辑地址", shortcut: "address")) { browser.focus(.address) }
                Button(menuTitle("搜索当前目录", shortcut: "search")) { browser.focus(.search) }
                    .disabled(browser.pane.directory == nil && !browser.pane.filtersCurrentItemsOnly)
                Button(menuTitle("高级搜索…", shortcut: "advancedSearch")) { browser.editAdvancedSearch() }
                    .disabled(browser.pane.directory == nil || browser.pane.resourceLibraryID != nil)
                button(browser.pairRemoteCommand(), shortcut: "pairRemote")
                button(browser.systemTerminalCommand(browser.pane.directory), shortcut: "systemTerminal")
                Button(menuTitle("聚焦侧栏", shortcut: "focusSidebar")) { browser.focus(.sidebar) }
                Button(menuTitle("聚焦文件列表", shortcut: "focusFiles")) { browser.focusOrReport(.files) }
                Button(menuTitle("上一个标签", shortcut: "previousTab")) { browser.cycleTab(-1) }
                Button(menuTitle("下一个标签", shortcut: "nextTab")) { browser.cycleTab(1) }
            }
        }
    }


    private func menuTitle(_ title: String, shortcut: String?) -> String {
        guard let shortcut else { return title }
        let label = library.settings.shortcut(for: shortcut).label
        return label.isEmpty ? title : "\(title)    \(label)"
    }

    private func button(_ resolve: @autoclosure @escaping () -> FileCommand, shortcut: String? = nil) -> some View {
        let command = resolve()
        return Button(menuTitle(command.title, shortcut: shortcut ?? command.key)) {
            let current = resolve()
            if current.enabled { current.perform() }
        }
        .disabled(!command.enabled)
    }
}

struct PreferencesView: View {
    @Bindable private var library = Library.shared
    @Environment(\.appTheme) private var theme
    @State private var editingMenu = false
    @State private var editingToolbar = false

    var body: some View {
        TabView(selection: Binding(get: { library.preferencesSection }, set: { next in
            guard next != library.preferencesSection else { return }
            if library.preferencesSection != .remote || library.remoteSetup.leave() {
                library.preferencesSection = next
            }
        })) {
            general.tabItem { Label("通用", systemImage: "gearshape") }.tag(PreferencesSection.general)
            DisplayPreferences().tabItem { Label("外观", systemImage: "display") }.tag(PreferencesSection.display)
            ShortcutPreferences().tabItem { Label("快捷键", systemImage: "keyboard") }.tag(PreferencesSection.shortcuts)
            VStack(spacing: 0) {
                RemotePreferences().id(library.remoteSetup.revision).id(library.importedRemoteRevision)
            }
            .tabItem { Label("远程位置", systemImage: "network") }.tag(PreferencesSection.remote)

            VStack(spacing: 0) {
                NetworkProxyPreferences().id(library.importedProxyRevision)
            }
            .tabItem { Label("代理", systemImage: "globe") }.tag(PreferencesSection.proxy)
        }.frame(width: 740, height: 620)
        .background(EditorCloseGuard {
            library.preferencesSection != .remote || library.remoteSetup.leave()
        })
    }

    private var general: some View {
        Form {
            VStack(alignment: .leading, spacing: 7) {
                LabeledContent("启动位置") {
                    Picker("启动位置", selection: $library.settings.startup) {
                        ForEach(Startup.available) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                }
                PreferencesSeparator()
                LabeledContent("指定目录") {
                    Button(library.settings.startupFolder?.url.path ?? "个人目录 · 选择…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.directoryURL = library.settings.startupFolder?.url ?? FileManager.default.homeDirectoryForCurrentUser
                        if panel.runModal() == .OK, let url = panel.url { library.settings.startupFolder = LocationReference(url) }
                    }
                    .settingsShortcut(.chooseStartupFolder)
                }
                .disabled(library.settings.startup != .folder)
                PreferencesSeparator()
                LabeledContent("新标签打开位置") {
                    Picker("新标签打开位置", selection: Binding(
                        get: { library.settings.newTabLocation ?? .previousTab },
                        set: { library.settings.newTabLocation = $0 }
                    )) {
                        ForEach(NewTabLocation.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden()
                }
                PreferencesSeparator()
                Picker("后台标签缓存时间", selection: Binding(
                    get: { library.settings.tabCacheLifetime ?? .fiveMinutes },
                    set: { library.settings.tabCacheLifetime = $0 }
                )) {
                    ForEach(TabCacheLifetime.allCases) { Text($0.title).tag($0) }
                }
                .help("后台标签到期后进入休眠，点回标签即可恢复")
                PreferencesSeparator()
                Picker("标签栏最大行数", selection: Binding(
                    get: { library.settings.maximumTabBarRows },
                    set: { library.settings.tabBarRows = $0 }
                )) {
                    ForEach(Preferences.tabBarRowOptions, id: \.self) { Text("\($0) 行").tag($0) }
                }
                PreferencesSeparator()
                LoginLaunchToggle()
                PreferencesSeparator()
                DefaultFileBrowserToggle()
                if library.settings.newTabLocation == .folder {
                    PreferencesSeparator()
                    LabeledContent("新标签默认目录") {
                        Button(library.settings.newTabFolder?.url.path ?? "个人目录 · 选择…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.directoryURL = library.settings.newTabFolder?.url ?? FileManager.default.homeDirectoryForCurrentUser
                            if panel.runModal() == .OK, let url = panel.url { library.settings.newTabFolder = LocationReference(url) }
                        }
                        .settingsShortcut(.chooseNewTabFolder)
                    }
                }
                PreferencesSeparator()
                Toggle("目录浏览显示当前目录", isOn: Binding(
                    get: { library.settings.showsDualBrowseRoot ?? false },
                    set: { library.settings.showsDualBrowseRoot = $0 }
                ))
                .toggleStyle(.switch)
                PreferencesSeparator()
                Toggle("显示隐藏项", isOn: $library.settings.hidden)
                PreferencesSeparator()
                Toggle("显示扩展名", isOn: $library.settings.extensions)
                PreferencesSeparator()
                Toggle("项目复选框", isOn: $library.settings.checkboxes)
                PreferencesSeparator()
                Toggle("悬停时展开搜索框", isOn: Binding(
                    get: { library.settings.searchFieldCollapses },
                    set: { library.settings.collapsesSearchField = $0 }
                ))
                PreferencesSeparator()
                Toggle("在本机保存剪贴板历史", isOn: Binding(
                    get: { library.settings.clipboardHistoryEnabled },
                    set: { library.settings.recordsClipboardHistory = $0 }
                ))
                PreferencesSeparator()
                Toggle("拖动时显示最近访问的文件夹", isOn: Binding(
                    get: { library.settings.recentFolderDropEnabled },
                    set: { library.settings.showsRecentFoldersDuringDrag = $0 }
                ))
                .disabled(!library.settings.recentAccessEnabled)
                .help("在快速访问中显示「最近访问」时可用")
            }
            Section("菜单与工具栏") {
                VStack(alignment: .leading, spacing: 7) {
                    Button("右键菜单…") { editingMenu = true }.settingsShortcut(.editContextMenus)
                    PreferencesSeparator()
                    Button("工具栏…") { editingToolbar = true }.settingsShortcut(.editSettingsToolbar)
                }
            }
            Section("侧栏板块") {
                let order = library.settings.orderedSidebarSections
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(order.enumerated()), id: \.element) { index, section in
                        if index > 0 { PreferencesSeparator() }
                        HStack {
                            Toggle(section.title, isOn: sidebarVisibility(section))
                                .toggleStyle(.checkbox)
                            Spacer()
                            sidebarOrderButton(section, offset: -1, disabled: index == 0)
                            sidebarOrderButton(section, offset: 1, disabled: index == order.count - 1)
                        }
                        .buttonStyle(AppButtonStyle.borderless)
                    }
                }
            }
            Section("详情列表默认列") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .leading), count: 4), spacing: 8) {
                    ForEach(DetailColumn.optionalColumns, id: \.self) { column in
                        Toggle(column.title, isOn: columnVisibility(column))
                    }
                }
                .toggleStyle(.checkbox)
            }
            Section("文件夹大小") {
                Toggle("计算并缓存文件夹大小", isOn: Binding(
                    get: { library.settings.cachesFolderSizes == true },
                    set: { library.settings.cachesFolderSizes = $0 }
                ))
                .toggleStyle(.checkbox)
            }
            Section("开发者工具") { ExternalDiffToolPicker() }
            ConfigurationBackupPreferences(library: library)
        }
        .sheet(isPresented: $editingToolbar) { ToolbarEditor(browser: nil) }
        .sheet(isPresented: $editingMenu) { MenuEditor(workspaceID: FileBrowserRequests.shared.visibleBrowser?.workspaceID, request: nil) }
        .formStyle(.grouped)
        .scrollContentBackground(theme == .standard ? .automatic : .hidden)
        .background(theme.windowColor)
    }

    private func columnVisibility(_ column: DetailColumn) -> Binding<Bool> {
        Binding(
            get: { (library.settings.detailColumns ?? DetailColumn.defaultColumns).contains(column) },
            set: { visible in
                var columns = library.settings.detailColumns ?? DetailColumn.defaultColumns
                if visible { columns.insert(column) } else { columns.remove(column) }
                library.settings.detailColumns = columns
            }
        )
    }

    private func sidebarOrderButton(_ section: SidebarSection, offset: Int, disabled: Bool) -> some View {
        let label = (offset < 0 ? "上移" : "下移") + section.title
        return Button(label, systemImage: offset < 0 ? "arrow.up" : "arrow.down") {
            var order = library.settings.orderedSidebarSections
            guard let index = order.firstIndex(of: section), order.indices.contains(index + offset) else { return }
            order.swapAt(index, index + offset)
            library.settings.sidebarSectionOrder = order
        }
        .labelStyle(.iconOnly)
        .disabled(disabled)
        .help(label)
    }

    private func sidebarVisibility(_ section: SidebarSection) -> Binding<Bool> {
        Binding(
            get: { library.settings.showsSidebar(section) },
            set: { visible in
                var hidden = library.settings.hiddenSidebarSections ?? []
                if visible { hidden.remove(section) } else { hidden.insert(section) }
                library.settings.hiddenSidebarSections = hidden
            }
        )
    }
}

struct PreferencesSeparator: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.055))
            .frame(height: 1 / displayScale)
            .accessibilityHidden(true)
    }
}

private struct LoginLaunchToggle: View {
    @Bindable private var library = Library.shared
    @State private var status = SMAppService.mainApp.status
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Toggle("登录时打开 SugarBarn", isOn: Binding(get: {
                LoginItem.requested(status)
            }, set: { enabled in
                do {
                    try LoginItem.setRequested(enabled)
                    issue = nil
                } catch { issue = error.localizedDescription }
                status = SMAppService.mainApp.status
            }))
            if status == .requiresApproval {
                Button("在系统设置中批准…") { SMAppService.openSystemSettingsLoginItems() }
            }
            if let issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
        }
        .onAppear { status = SMAppService.mainApp.status }
        .onChange(of: library.importedLoginItemRevision) {
            status = SMAppService.mainApp.status
            issue = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
    }
}

private struct DefaultFileBrowserToggle: View {
    @State private var enabled = DefaultFileBrowser.isEnabled
    @State private var issue: String?
    @State private var updating = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("设为默认文件浏览器", isOn: Binding(get: { enabled }, set: { value in
                updating = true
                Task { @MainActor in
                    do {
                        try await DefaultFileBrowser.setEnabled(value)
                        issue = nil
                    } catch { issue = error.localizedDescription }
                    enabled = DefaultFileBrowser.isEnabled
                    updating = false
                }
            }))
            .toggleStyle(.switch)
            .disabled(updating)
            .help("让系统打开目录及定位项目时使用 SugarBarn。关闭后将由访达接管 SugarBarn 当前负责的目录打开操作。")
            if let issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
        }
        .onAppear { enabled = DefaultFileBrowser.isEnabled }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            enabled = DefaultFileBrowser.isEnabled
        }
    }
}
