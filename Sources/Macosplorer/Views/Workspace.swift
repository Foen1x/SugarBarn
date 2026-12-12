import AppKit
import FileCore
import SwiftUI

@MainActor
private final class WorkspaceBrowser: ObservableObject {
    let browser = Browser()
}

struct Workspace: View {
    let movedTab: UUID?
    @StateObject private var model = WorkspaceBrowser()
    @Environment(\.openWindow) private var openWindow
    private var browser: Browser { model.browser }
    private var sideModules: [WorkspaceModule] { browser.visibleWorkspaceModules(in: .right) }
    private var bottomModules: [WorkspaceModule] { browser.visibleWorkspaceModules(in: .bottom) }

    private var contentMinimumWidth: CGFloat {
        let fileArea = browser.tab.split ? 363.0 : 225.0
        let side = sideModules.isEmpty ? 0.0 : 227.0
        let bottom = Double(bottomModules.count) * 180 + 4
        return max(455, fileArea + side, bottom)
    }

    private var windowMinimumHeight: CGFloat {
        browser.bottom != nil && !bottomModules.isEmpty ? 515 : 420
    }

    var body: some View {
        HSplitView {
            Sidebar(browser: browser)
                .frame(minWidth: 170, idealWidth: 210, maxWidth: 310, maxHeight: .infinity)
            VStack(spacing: 0) {
                tabBar
                Divider()
                NavigationBar(browser: browser)
                CommandBar(browser: browser)
                Divider()
                VSplitView {
                    if sideModules.isEmpty {
                        fileArea
                    } else {
                        HSplitView {
                            fileArea
                            VSplitView {
                                ForEach(sideModules) { module in
                                    WorkspaceModulePane(browser: browser, module: module)
                                }
                            }
                            .frame(minWidth: 225, idealWidth: 280, maxWidth: 625)
                        }
                    }
                    if browser.bottom == .stack { StackPanel(browser: browser).frame(minHeight: 130, idealHeight: 190) }
                    if browser.bottom == .terminal, let terminal = browser.terminal {
                        TerminalPanel(browser: browser, terminal: terminal).frame(minHeight: 145, idealHeight: 205)
                    }
                    if !bottomModules.isEmpty {
                        HSplitView {
                            ForEach(bottomModules) { module in
                                WorkspaceModulePane(browser: browser, module: module).frame(minWidth: 180)
                            }
                        }.frame(minHeight: 130, idealHeight: 180)
                    }
                }
                Divider()
                statusBar
            }
            .frame(minWidth: contentMinimumWidth, maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
        }
        .frame(minWidth: contentMinimumWidth + 175, minHeight: windowMinimumHeight)
        .background(Color(nsColor: .windowBackgroundColor))
        .focusedSceneValue(\.browser, browser)
        .task {
            RemoteMounts.shared.refresh(browser.library.remoteMappings)
            RemoteSessions.shared.start()
            RemoteSessions.shared.restoreWorkspace(browser.workspaceID)
        }
        .task(id: movedTab) { browser.acceptMovedTab(movedTab) }
        .onChange(of: browser.library.remoteMappings) { previous, current in
            browser.refreshRemoteRoots(from: previous, to: current)
        }
        .onChange(of: browser.library.resourceLibraries) { _, _ in browser.refreshResourceLibraries() }
        .onChange(of: browser.library.volumeRevision) { _, _ in
            browser.refreshVolumes()
            RemoteMounts.shared.refresh(browser.library.remoteMappings)
        }
        .onChange(of: browser.settings.hidden) { _, _ in browser.updateHidden() }
        .onChange(of: browser.operations.revision) { _, _ in browser.refreshAll() }
        .background(WindowLifecycle(browser: browser))
        .inspector(isPresented: Binding(get: { browser.showingInspector }, set: { browser.showingInspector = $0 })) {
            MetadataInspector(browser: browser)
        }
        .modifier(WorkspaceSheets(browser: browser))
    }

    private var tabBar: some View {
        HStack(spacing: 5) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(browser.tabs) { tab in
                        HStack(spacing: 4) {
                            TabDropTarget(browser: browser, tab: tab)
                                .frame(width: min(150, max(58, CGFloat(tab.label.count) * 9 + 24)), height: 20)
                            Button("关闭 \(tab.label)", systemImage: "xmark") { browser.closeTab(tab) }
                                .labelStyle(.iconOnly).font(.system(size: 9)).buttonStyle(.plain)
                        }
                        .padding(.vertical, 6).padding(.horizontal, 8)
                        .background(tab.id == browser.activeID ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor).opacity(0.6),
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contextMenu { ConfiguredMenuActions(browser: browser, object: .tab, defaults: browser.tabCommands(tab, open: openWindow)) }
                        .modifier(KeyboardContextMenu { browser.configuredMenu(.tab, defaults: browser.tabCommands(tab, open: openWindow)) })
                    }
                }
            }
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.trailing)
            Button("新建标签", systemImage: "plus") { browser.newTab() }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("新建标签 ⌘T")
        }
        .padding(.horizontal, 10).frame(height: 38)
        .background(.bar)
    }

    @ViewBuilder
    private var fileArea: some View {
        if browser.tab.split, let right = browser.tab.right {
            HSplitView {
                PaneContainer(browser: browser, pane: browser.tab.left, position: "左窗格").frame(minWidth: 180)
                PaneContainer(browser: browser, pane: right, position: "右窗格").frame(minWidth: 180)
            }
        } else {
            PaneContainer(browser: browser, pane: browser.tab.left, position: "文件")
        }
    }

    private var statusBar: some View {
        HStack(spacing: 9) {
            let pane = browser.pane
            let count = pane.remoteLocation == nil ? pane.rows.count : pane.remoteRows.count
            let selectedCount = pane.remoteLocation == nil ? pane.selection.count : pane.remoteSelection.count
            Text("\(count) 项 · 已选 \(selectedCount) 项").monospacedDigit()
                .accessibilityLabel("\(browser.tab.split ? browser.tab.onRight ? "右窗格" : "左窗格" : "文件列表")，\(count) 项，已选 \(selectedCount) 项")
            if let drag = browser.dragMessage {
                Label(drag, systemImage: "arrow.down.to.line").foregroundStyle(Color.accentColor)
            } else if let notice = browser.operations.notice {
                Text(notice.title).lineLimit(1).help(notice.title)
                if let url = notice.location {
                    Button("查看位置") { if (try? FileEntry(url))?.browsable == true { browser.go(url) } else { browser.locate(url) } }
                }
                if browser.operations.undoAction != nil {
                    Button(browser.operations.undoAction?.title ?? "撤销") { browser.operations.undo() }
                        .disabled(browser.operations.running || browser.operations.undoing)
                }
                if notice.title.contains("查看暂存区") {
                    Button("查看暂存区") { browser.bottom = .stack }
                }
                Button("关闭提示", systemImage: "xmark") { browser.operations.notice = nil }.labelStyle(.iconOnly)
            }
            Spacer(minLength: 3)
            Button("暂存区 \(browser.operations.stack.count)", systemImage: "tray.full") { browser.toggleStack() }
                .help("暂存区 · \(browser.operations.stack.count) 项")
            Button("终端", systemImage: "terminal") { browser.showTerminal() }
                .disabled(pane.directory == nil && pane.remoteLocation == nil && browser.terminal == nil)
                .help("显示或收起终端 \(browser.settings.terminalShortcut.rawValue)")
            let taskCount = browser.operations.jobs.filter { $0.running || $0.scheduled || $0.failed > 0 }.count
                + RemoteTransfers.shared.items.count { $0.needsWork }
            Button(taskCount > 0 ? "任务 \(taskCount)" : "任务中心", systemImage: "list.bullet.rectangle") {
                browser.showingTasks = true
            }
        }
        .font(.caption).buttonStyle(.borderless).padding(.horizontal, 9).frame(height: 30)
        .background(.bar)
    }
}

private struct WorkspaceSheets: ViewModifier {
    @Bindable var browser: Browser
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        let common = content
            .sheet(isPresented: $browser.showingTasks) { TaskPanel(browser: browser) }
            .sheet(item: $browser.info) { InformationPanel(browser: browser, entry: $0) }
        let searchAndRename = common
            .sheet(item: $browser.batchRename) { BatchRenameSheet(browser: browser, request: $0) }
            .sheet(item: $browser.advancedSearchRequest) { AdvancedSearchSheet(browser: browser, request: $0) }
        let fileTools = searchAndRename
            .sheet(item: $browser.permissionRequest) { PermissionsSheet(browser: browser, request: $0) }
            .sheet(item: $browser.comparisonRequest) { DirectoryComparisonSheet(browser: browser, request: $0) }
        let extra = fileTools
            .sheet(isPresented: $browser.showingWorkspaces) { WorkspacesSheet(browser: browser) }
            .sheet(item: $browser.archiveRequest) { ArchiveSheet(browser: browser, request: $0) }
            .sheet(item: $browser.syncRequest) { DirectorySyncSheet(browser: browser, request: $0) }
        let selection = extra.sheet(isPresented: $browser.showingConditionalSelection) {
            ConditionalSelectionSheet(browser: browser, pane: browser.pane)
        }
        let withSurvey = selection
            .sheet(item: $browser.diskSurveyRequest) { DiskSurveySheet(browser: browser, request: $0) }
            .sheet(item: $browser.developerToolRequest) { DeveloperToolSheet(browser: browser, request: $0) }
            .sheet(isPresented: $browser.editingWorkspaceModules) { WorkspaceModuleEditor(browser: browser) }
            .sheet(item: $browser.remotePairingRequest) { RemotePairingSheet(browser: browser, request: $0) }
            .sheet(item: $browser.legacySCPRequest) { LegacySCPSheet(mapping: $0) }
        let withActions = withSurvey
            .sheet(isPresented: $browser.showingRemoteActions) { RemoteActionsSheet() }
            .sheet(item: $browser.remoteActionPreview, onDismiss: {
                if browser.remoteActionQueued {
                    browser.remoteActionQueued = false
                    browser.showingTasks = true
                }
            }) { RunRemoteActionSheet(browser: browser, action: $0) }
        let withMenuEditor = withActions.sheet(item: $browser.menuEditor) { MenuEditor(workspaceID: browser.workspaceID, request: $0) }
        let withToolbarEditor = withMenuEditor.sheet(isPresented: $browser.showingToolbarEditor) { ToolbarEditor(browser: browser) }
        return withToolbarEditor.sheet(item: $browser.resourceLibraryDraft) {
            ResourceLibrarySheet(browser: browser, edit: $0)
        }
        .sheet(isPresented: $browser.showingActionSearch, onDismiss: { browser.finishActionSearch(openWindow: openWindow) }) {
            ActionSearchSheet(browser: browser)
        }
    }
}

private struct PaneContainer: View {
    let browser: Browser
    let pane: Pane
    let position: String

    private var active: Bool { browser.pane.id == pane.id }
    var body: some View {
        VStack(spacing: 0) {
            if browser.tab.split {
                HStack(spacing: 7) {
                    Circle().fill(active ? Color.accentColor : .secondary.opacity(0.3)).frame(width: 6, height: 6)
                    Text(pane.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text(pane.remoteLocation?.path.absolute ?? pane.directory?.path ?? pane.location?.url.path ?? "").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9).frame(height: 29).contentShape(Rectangle())
                .onTapGesture { browser.activate(pane); browser.focusOrReport(.files) }
                .help(pane.directory?.path ?? "主页")
                .background(active ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor))
                .accessibilityLabel("\(position)，\(active ? "活动" : "非活动")，\(pane.location?.name ?? "主页")")
                Divider()
            }
            if let remote = pane.remoteLocation { RemoteDirectoryView(browser: browser, pane: pane, location: remote) }
            else if pane.isHome { HomePanel(browser: browser, pane: pane) }
            else if pane.viewMode == .columns, pane.directory != nil, !pane.showsSource {
                ColumnBrowser(browser: browser, pane: pane) { listing }
            } else { listing }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay {
            if active && browser.tab.split {
                Rectangle().strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 1).allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(position + (active ? "，活动窗格" : ""))
    }

    private var listing: some View {
        VStack(spacing: 0) {
            if !pane.missingLibraryMembers.isEmpty {
                Menu("部分资料未显示 · \(pane.missingLibraryMembers.count) 个位置") {
                    ForEach(pane.missingLibraryMembers, id: \.self) { Text($0) }
                }
                .padding(.horizontal, 9).frame(height: 26)
                Divider()
            }
            if pane.hasSearch {
                HStack(spacing: 8) {
                    if pane.searching { ProgressView().controlSize(.small) }
                    if pane.searchStopped { Text("搜索已取消") }
                    else if pane.advancedSearch != nil {
                        Text("高级搜索 · \(pane.rows.count) 项")
                        if let root = pane.directory {
                            Text(root.path).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(.secondary).help(AdvancedSearch.scopeDescription)
                        }
                        Button("条件…") { browser.editAdvancedSearch(in: pane) }.buttonStyle(.link)
                    } else {
                        Text(pane.isSearch ? "递归搜索 · \(pane.rows.count) 项" : "筛选本层 · \(pane.rows.count) 项")
                    }
                    if pane.skipped > 0 { Text("跳过 \(pane.skipped) 个无法读取的位置").foregroundStyle(.secondary) }
                    Spacer(minLength: 2)
                    if pane.searching { Button("取消") { pane.stopSearch() }.buttonStyle(.link) }
                    Button("退出") { pane.applySearch(""); browser.focus(.files) }.buttonStyle(.link)
                }.font(.caption).padding(.horizontal, 9).frame(height: 26)
                Divider()
            }
            if pane.viewMode == .icons, browser.settings.checkboxes {
                HStack {
                    let all = Set(pane.rows.map(\.id))
                    let count = pane.selection.intersection(all).count
                    Button(count == 0 ? "☐ 选择可见项目" : count == all.count ? "☑ 取消全选" : "⊟ 选择全部可见项目") {
                        if count != 0 && count == all.count { pane.selection.subtract(all) }
                        else { pane.selection.formUnion(all) }
                    }.buttonStyle(.borderless).disabled(all.isEmpty).accessibilityLabel("已选 \(count) 个可见项目")
                    Spacer()
                }.font(.caption).padding(.horizontal, 9)
            }
            ZStack {
                FileSurface(browser: browser, pane: pane, entries: pane.rows, selection: pane.selection,
                            extensions: browser.settings.extensions, checkboxes: browser.settings.checkboxes,
                            search: pane.showsSource, sort: pane.sort, ascending: pane.ascending, visibleColumns: pane.visibleColumns,
                            columnWidths: pane.columnWidths,
                            grouping: pane.grouping,
                            renameRequest: pane.renameRequest, focusRequest: pane.focusRequest,
                            revealSelection: pane.revealSelection, scrollRequest: pane.scrollRequest,
                            marked: FileClipboard.shared.cutPaths.filter { FileClipboard.shared.marked(URL(fileURLWithPath: $0)) })
                    .id(SurfaceIdentifier(pane: pane.id, mode: pane.viewMode))
                if let message = pane.message, pane.rows.isEmpty {
                    VStack(spacing: 9) {
                        Image(systemName: pane.directory == nil ? "externaldrive.badge.exclamationmark" : "folder.badge.questionmark")
                            .font(.system(size: 27)).foregroundStyle(.secondary)
                        Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary).textSelection(.enabled)
                        HStack {
                            Button(pane.directory == nil ? "检查连接" : "重试") { browser.library.refreshVolumes() }
                            Button("选择位置授权…") { browser.grantLocation() }
                        }
                    }.padding()
                } else if pane.rows.isEmpty && pane.hasSearch && !pane.searching {
                    VStack(spacing: 9) {
                        Text("没有匹配项目").font(.headline)
                        HStack {
                            if pane.advancedSearch != nil {
                                Button("调整条件…") { browser.editAdvancedSearch(in: pane) }
                            } else if pane.resourceLibraryID == nil {
                                Button(pane.scope == .recursive ? "筛选本层" : "搜索子文件夹") {
                                    pane.applySearch(pane.filter, scope: pane.scope == .recursive ? .current : .recursive)
                                }
                            }
                            Button("清除条件") { pane.applySearch(""); browser.focus(.files) }
                        }
                    }.padding()
                } else if pane.rows.isEmpty && !pane.searching {
                    if pane.loading { ProgressView("正在读取…").controlSize(.small).allowsHitTesting(false) }
                    else { Text("此文件夹为空").foregroundStyle(.secondary).allowsHitTesting(false) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private struct SurfaceIdentifier: Hashable {
        var pane: UUID
        var mode: PaneViewMode
    }
}

private struct HomePanel: View {
    let browser: Browser
    let pane: Pane
    var body: some View {
        let _ = browser.library.volumeRevision
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                Text("主页").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 16) { sections }
                    VStack(alignment: .leading, spacing: 16) { sections }
                }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
        .simultaneousGesture(TapGesture().onEnded { browser.activate(pane) })
    }

    @ViewBuilder private var sections: some View {
        group("收藏的文件", icon: "star", rows: browser.library.favorites) { row in
            Button("移出收藏") { browser.library.favorites.removeAll { $0.id == row.id } }
        }
        group("最近打开", icon: "clock", rows: browser.library.recent, clear: { browser.library.recent.removeAll() }) { row in
            Button("从最近打开中移除") { browser.library.recent.removeAll { $0.id == row.id } }
        }
        group("固定目录", icon: "pin", rows: browser.library.pins) { row in
            Button("取消固定") { browser.library.pins.removeAll { $0.id == row.id } }
        }
    }

    private func group<Actions: View>(_ title: String, icon: String, rows: [LocationReference], clear: (() -> Void)? = nil,
                                      @ViewBuilder actions: @escaping (LocationReference) -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: icon).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if let clear, !rows.isEmpty { Button("清空", action: clear).buttonStyle(.link).font(.caption) }
            }
            if rows.isEmpty { Text("暂无项目").foregroundStyle(.secondary).font(.callout) }
            ForEach(rows) { row in
                let offline = row.availableURL == nil
                Button {
                    browser.activate(pane)
                    browser.openLocation(row)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name).lineLimit(1)
                        Text(offline ? "\(row.volume?.name ?? row.name) · 离线 · 检查连接" : row.url.deletingLastPathComponent().path)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).focusable().help(row.url.path)
                .contextMenu {
                    if offline { Button("检查连接") { browser.openLocation(row) } }
                    else {
                        Button("打开") { browser.activate(pane); browser.openLocation(row) }
                        Button("打开所在目录并选中") { if let url = row.availableURL { browser.activate(pane); browser.locate(url) } }
                    }
                    Button("复制完整路径") { browser.copyPaths([row.availableURL ?? row.url]) }
                    actions(row)
                }
            }
        }
        .padding(12).frame(minWidth: 176, maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5)))
    }
}

private struct WindowLifecycle: NSViewRepresentable {
    let browser: Browser

    func makeNSView(context: Context) -> WindowProbe {
        let view = WindowProbe()
        view.browser = browser
        return view
    }

    func updateNSView(_ nsView: WindowProbe, context: Context) {}

    final class WindowProbe: NSView {
        weak var browser: Browser?
        private var observer: NSObjectProtocol?
        private var keyMonitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            observer = nil
            keyMonitor = nil
            if let window {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
                    guard let self, let window, event.window === window, let browser = self.browser else { return event }
                    let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
                    let shortcut = browser.settings.terminalShortcut
                    if flags == shortcut.modifiers, event.charactersIgnoringModifiers?.lowercased() == shortcut.key {
                        browser.showTerminal()
                        return nil
                    }
                    if window.firstResponder is DroppableTerminalView { return event }
                    if !(window.firstResponder is NSTextView),
                       flags == (browser.settings.keys == .mac ? .command : .control),
                       event.charactersIgnoringModifiers?.lowercased() == "l" {
                        browser.focus(.address)
                        return nil
                    }
                    if event.keyCode == 48 && flags == .option && browser.tab.split {
                        browser.switchPane()
                        return nil
                    }
                    if event.keyCode == 48 && (flags == .control || flags == [.control, .shift]) {
                        browser.cycleTab(flags.contains(.shift) ? -1 : 1)
                        return nil
                    }
                    return event
                }
                observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
                    [weak self] _ in MainActor.assumeIsolated {
                        self?.browser?.saveWorkspace()
                        self?.browser?.closeAllTerminals()
                    }
                }
            }
        }
        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        }
    }
}
