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
    @Environment(\.appTheme) private var theme
    private var browser: Browser { model.browser }
    private var sideModules: [WorkspaceModule] { browser.visibleWorkspaceModules(in: .right) }
    private var bottomModules: [WorkspaceModule] { browser.visibleWorkspaceModules(in: .bottom) }

    private var contentMinimumWidth: CGFloat {
        let left = PaneContainer.minimumWidth(for: browser.tab.left)
        let right = browser.tab.split ? browser.tab.right.map { PaneContainer.minimumWidth(for: $0) + 3 } : nil
        let fileArea = left + (right ?? 0)
        let side = sideModules.isEmpty ? 0.0 : 227.0
        let bottom = Double(bottomModules.count) * 180 + 4
        return max(455, fileArea + side, bottom)
    }

    private var windowMinimumHeight: CGFloat {
        browser.bottom != nil && !bottomModules.isEmpty ? 515 : 420
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            workspaceContent
        }
        .frame(minWidth: contentMinimumWidth + 175, minHeight: windowMinimumHeight)
        .background(theme.windowColor)
        .ignoresSafeArea(.container, edges: .top)
        .focusedSceneValue(\.browser, browser)
        .task {
            browser.recordViewedFolder()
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
        .onChange(of: browser.settings.tabCacheLifetime) { _, _ in browser.scheduleTabExpiry() }
        .onChange(of: browser.operations.revision) { _, _ in browser.refreshAll() }
        .background(WindowLifecycle(browser: browser, openWindow: openWindow))
        .inspector(isPresented: Binding(get: { browser.showingInspector }, set: { browser.showingInspector = $0 })) {
            MetadataInspector(browser: browser)
        }
        .modifier(WorkspaceSheets(browser: browser))
    }

    private var workspaceContent: some View {
        HSplitView {
            Sidebar(browser: browser)
                .frame(minWidth: 170, idealWidth: 210, maxWidth: 310, maxHeight: .infinity)
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    NavigationBar(browser: browser)
                    CommandBar(browser: browser)
                }
                .background(theme.palette == nil ? Color.clear : theme.windowColor)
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
                .overlay(alignment: .topTrailing) {
                    if browser.showsRecentFolderDrop {
                        GeometryReader { geometry in
                            RecentFolderDropPanel(browser: browser)
                                .frame(width: 214, height: max(0, min(400, geometry.size.height - 150)), alignment: .top)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        }
                    }
                }
                .overlay(alignment: .bottom) {
                    if browser.showsStackWhileDragging && browser.bottom != .stack {
                        StackPanel(browser: browser)
                            .frame(height: 150)
                            .overlay(alignment: .top) { Rectangle().fill(theme.accentColor).frame(height: 1).allowsHitTesting(false) }
                    }
                }
                Divider()
                statusBar
            }
            .frame(minWidth: contentMinimumWidth, maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
        }
    }

    private var tabBar: some View {
        HStack(spacing: 5) {
            Text("SugarBarn")
                .font(.callout.weight(.semibold))
                .fixedSize()
                .padding(.leading, 74)
                .padding(.trailing, 8)
                .frame(maxHeight: .infinity)
                .overlay { WindowDragRegion(onDoubleClick: browser.toggleWindowMaximized).accessibilityHidden(true) }
            GeometryReader { bounds in
                let usedWidth = browser.tabs.reduce(CGFloat.zero) { $0 + tabLabelWidth($1) + 42 } - 4
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 0) {
                            HStack(spacing: 4) {
                                ForEach(browser.tabs) { tab in tabItem(tab).id(tab.id) }
                            }
                            if bounds.size.width > usedWidth {
                                WindowDragRegion(onDoubleClick: browser.toggleWindowMaximized)
                                    .frame(width: bounds.size.width - usedWidth, height: 32)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .onChange(of: browser.activeID, initial: true) { _, id in proxy.scrollTo(id) }
                }
            }
            Button("新建标签", systemImage: "plus") { browser.newTab() }
                .labelStyle(.iconOnly).buttonStyle(AppButtonStyle.borderless)
                .help("新建标签 \(browser.settings.shortcut(for: "newTab").label)")
        }
        .padding(.trailing, 10).frame(height: 32)
        .background(theme.chromeBackground)
    }

    private func tabLabelWidth(_ tab: BrowserTab) -> CGFloat {
        min(150, max(58, CGFloat(tab.label.count) * 9 + 24))
    }

    private func tabItem(_ tab: BrowserTab) -> some View {
        HStack(spacing: 4) {
            TabDropTarget(browser: browser, tab: tab, sleeping: tab.isSleeping).frame(width: tabLabelWidth(tab), height: 20)
            Button("关闭 \(tab.label)", systemImage: "xmark") { browser.closeTab(tab) }
                .labelStyle(.iconOnly)
                .buttonStyle(TabCloseStyle())
                .help("关闭标签")
        }
        .padding(.vertical, 2).padding(.leading, 8).padding(.trailing, 2)
        .background(tab.id == browser.activeID ? theme.selectionColor(fallbackOpacity: 0.14) : theme.controlColor.opacity(0.6),
                    in: RoundedRectangle(cornerRadius: 5))
        .modifier(KeyboardContextMenu { browser.configuredMenu(.tab, defaults: browser.tabCommands(tab, open: openWindow)) })
    }

    private struct TabCloseStyle: ButtonStyle {
        @Environment(\.appTheme) private var theme
        @State private var hovering = false

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(theme.palette == nil && !hovering ? .secondary : theme.buttonColor)
                .frame(width: 24, height: 24)
                .background(theme.buttonColor.opacity(configuration.isPressed ? 0.15 : hovering ? 0.08 : 0),
                            in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }

    @ViewBuilder
    private var fileArea: some View {
        if browser.tab.split, let right = browser.tab.right {
            HSplitView {
                PaneContainer(browser: browser, pane: browser.tab.left, position: "左窗格")
                PaneContainer(browser: browser, pane: right, position: "右窗格")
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
                Label(drag, systemImage: "arrow.down.to.line").foregroundStyle(theme.accentColor)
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
                .help("显示或收起终端 \(browser.settings.shortcut(for: "terminal").label)")
            let taskCount = browser.operations.jobs.filter { $0.running || $0.scheduled || $0.failed > 0 }.count
                + RemoteTransfers.shared.items.count { $0.needsWork }
            Button(taskCount > 0 ? "任务 \(taskCount)" : "任务中心", systemImage: "list.bullet.rectangle") {
                browser.showingTasks = true
            }
            Button("剪贴板历史", systemImage: "clipboard") { browser.showingClipboardHistory = true }
                .labelStyle(.iconOnly)
                .help(["剪贴板历史", browser.settings.shortcut(for: ClipboardHotKey.action).label]
                    .filter { !$0.isEmpty }.joined(separator: "  "))
        }
        .font(.caption).buttonStyle(AppButtonStyle.borderless).padding(.horizontal, 9).frame(height: 30)
        .background(theme.chromeBackground)
    }
}

private struct WindowDragRegion: NSViewRepresentable {
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> DragView { DragView() }

    func updateNSView(_ nsView: DragView, context: Context) {
        nsView.onDoubleClick = onDoubleClick
    }

    final class DragView: NSView {
        var onDoubleClick: (() -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { onDoubleClick?() }
            else { window?.performDrag(with: event) }
        }
    }
}

private struct WorkspaceSheets: ViewModifier {
    @Bindable var browser: Browser
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        let common = content
            .sheet(isPresented: $browser.showingTasks) { TaskPanel(browser: browser) }
            .sheet(isPresented: $browser.showingClipboardHistory) {
                ClipboardHistoryPanel(windowSize: browser.window?.contentView?.bounds.size ?? CGSize(width: 1140, height: 720))
            }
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
    @Environment(\.appTheme) private var theme

    static func minimumWidth(for pane: Pane) -> CGFloat {
        pane.showsDualBrowse ? DualBrowseView<EmptyView>.minimumWidth : 180
    }

    private var active: Bool { browser.pane.id == pane.id }
    var body: some View {
        VStack(spacing: 0) {
            if browser.tab.split {
                HStack(spacing: 7) {
                    Circle().fill(active ? theme.detailColor : .secondary.opacity(0.3)).frame(width: 6, height: 6)
                    Text(pane.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text(pane.remoteLocation?.path.absolute ?? pane.directory?.path ?? pane.location?.url.path ?? "").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9).frame(height: 29).contentShape(Rectangle())
                .onTapGesture { browser.activate(pane); browser.focusOrReport(.files) }
                .help(pane.directory?.path ?? "主页")
                .background(active ? theme.selectionColor(fallbackOpacity: 0.10) : theme.controlColor)
                .accessibilityLabel("\(position)，\(active ? "活动" : "非活动")，\(pane.location?.name ?? "主页")")
                Divider()
            }
            if let remote = pane.remoteLocation {
                RemoteDirectoryView(browser: browser, pane: pane, location: remote)
            } else if pane.viewMode == .dualBrowse, let root = pane.dualBrowseRoot {
                DualBrowseView(browser: browser, pane: pane, root: root) { localContent }
            } else {
                localContent
            }
        }
        .frame(minWidth: Self.minimumWidth(for: pane), maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surfaceColor)
        .overlay {
            if active && browser.tab.split {
                Rectangle().strokeBorder(theme.accentColor.opacity(0.75), lineWidth: 1).allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(position + (active ? "，活动窗格" : ""))
        .onChange(of: browser.settings.cachesFolderSizes) { _, _ in pane.folderSizeDidChange() }
    }

    @ViewBuilder
    private var localContent: some View {
        if pane.isHome {
            HomePanel(browser: browser, pane: pane)
        } else if pane.viewMode == .columns, pane.directory != nil, !pane.showsSource {
            ColumnBrowser(browser: browser, pane: pane) { listing }
        } else {
            listing
        }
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
                        Button("条件与保存…") { browser.editAdvancedSearch(in: pane) }.buttonStyle(AppButtonStyle.link)
                    } else {
                        Text(pane.isSearch ? "递归搜索 · \(pane.rows.count) 项" : "筛选本层 · \(pane.rows.count) 项")
                    }
                    if pane.skipped > 0 { Text("跳过 \(pane.skipped) 个无法读取的位置").foregroundStyle(.secondary) }
                    Spacer(minLength: 2)
                    if pane.searching { Button("取消") { pane.stopSearch() }.buttonStyle(AppButtonStyle.link) }
                    Button("退出") { pane.applySearch(""); browser.focus(.files) }.buttonStyle(AppButtonStyle.link)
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
                    }.buttonStyle(AppButtonStyle.borderless).disabled(all.isEmpty).accessibilityLabel("已选 \(count) 个可见项目")
                    Spacer()
                }.font(.caption).padding(.horizontal, 9)
            }
            ZStack {
                FileSurface(browser: browser, pane: pane, entries: pane.rows, selection: pane.selection,
                            extensions: browser.settings.extensions, checkboxes: browser.settings.checkboxes,
                            search: pane.showsSource, sort: pane.sort, ascending: pane.ascending, visibleColumns: pane.visibleColumns,
                            sortColumn: pane.sortColumn,
                            sortsByRecentAccess: pane.sortsByRecentAccess,
                            columnWidths: pane.columnWidths,
                            grouping: pane.presentation.treeRows == nil ? pane.grouping : .none,
                            renameRequest: pane.renameRequest, focusRequest: pane.focusRequest,
                            revealSelection: pane.revealSelection, scrollRequest: pane.scrollRequest,
                            marked: FileClipboard.shared.cutPaths,
                            folderSizesEnabled: browser.settings.cachesFolderSizes == true, listingRevision: pane.listingRevision,
                            rowsRevision: pane.rowsRevision, rowIndexes: pane.presentation.indexes,
                            treeRows: pane.presentation.treeRows,
                            treeUpdate: pane.presentation.treeUpdate,
                            fileIconTheme: browser.selectedFileIconTheme,
                            fileIconThemeRevision: FileIconThemeStore.shared.revision)
                    .id(SurfaceIdentifier(pane: pane.id, mode: pane.viewMode))
                if let message = pane.message, pane.rows.isEmpty {
                    VStack(spacing: 9) {
                        Image(systemName: pane.directory == nil ? "externaldrive.badge.exclamationmark" : "folder.badge.questionmark")
                            .font(.system(size: 27)).foregroundStyle(.secondary)
                        Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary).textSelection(.enabled)
                        HStack {
                            if pane.isRecentFiles {
                                Button("重试") { pane.reload() }
                            } else {
                                Button(pane.directory == nil ? "检查连接" : "重试") { browser.library.refreshVolumes() }
                                Button("选择位置授权…") { browser.grantLocation() }
                            }
                        }
                    }.padding()
                } else if pane.rows.isEmpty && pane.hasSearch && !pane.searching {
                    VStack(spacing: 9) {
                        Text("没有匹配项目").font(.headline)
                        HStack {
                            if pane.advancedSearch != nil {
                                Button("调整条件…") { browser.editAdvancedSearch(in: pane) }
                            } else if !pane.filtersCurrentItemsOnly {
                                Button(pane.scope == .recursive ? "筛选本层" : "搜索子文件夹") {
                                    pane.applySearch(pane.filter, scope: pane.scope == .recursive ? .current : .recursive)
                                }
                            }
                            Button("清除条件") { pane.applySearch(""); browser.focus(.files) }
                        }
                    }.padding()
                } else if pane.rows.isEmpty && !pane.searching {
                    if pane.loading { ProgressView("正在读取…").controlSize(.small).allowsHitTesting(false) }
                    else {
                        Text(pane.isRecentFiles ? "Spotlight 中暂无最近访问的文件" : "此文件夹为空")
                            .foregroundStyle(.secondary).allowsHitTesting(false)
                    }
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
    @Environment(\.appTheme) private var theme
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
            Button("移出收藏", systemImage: "star.slash") { browser.library.favorites.removeAll { $0.id == row.id } }
                .labelStyle(.titleAndIcon)
        }
        group("最近打开", icon: "clock", rows: browser.library.recent, clear: { browser.library.recent.removeAll() }) { row in
            Button("从最近打开中移除", systemImage: "minus.circle") { browser.library.recent.removeAll { $0.id == row.id } }
                .labelStyle(.titleAndIcon)
        }
        group("固定目录", icon: "pin", rows: browser.library.pins) { row in
            Button("取消固定", systemImage: "pin.slash") { browser.library.removeQuickAccessFolder(row) }
                .labelStyle(.titleAndIcon)
        }
    }

    private func group<Actions: View>(_ title: String, icon: String, rows: [LocationReference], clear: (() -> Void)? = nil,
                                      @ViewBuilder actions: @escaping (LocationReference) -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: icon).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if let clear, !rows.isEmpty { Button("清空", action: clear).buttonStyle(AppButtonStyle.link).font(.caption) }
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
                .buttonStyle(AppButtonStyle.plain).focusable().help(row.url.path)
                .contextMenu {
                    if offline {
                        Button("检查连接", systemImage: "network") { browser.openLocation(row) }.labelStyle(.titleAndIcon)
                    }
                    else {
                        Button("打开", systemImage: "arrow.up.forward.app") { browser.activate(pane); browser.openLocation(row) }
                            .labelStyle(.titleAndIcon)
                        Button("打开所在目录并选中", systemImage: "scope") {
                            if let url = row.availableURL { browser.activate(pane); browser.locate(url) }
                        }.labelStyle(.titleAndIcon)
                    }
                    Button("复制完整路径", systemImage: "link") { browser.copyPaths([row.availableURL ?? row.url]) }
                        .labelStyle(.titleAndIcon)
                    actions(row)
                }
            }
        }
        .padding(12).frame(minWidth: 176, maxWidth: .infinity, alignment: .leading)
        .background(theme.controlColor, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5)))
    }
}

private struct WindowLifecycle: NSViewRepresentable {
    let browser: Browser
    let openWindow: OpenWindowAction

    func makeNSView(context: Context) -> WindowProbe {
        let view = WindowProbe()
        view.browser = browser
        view.openWindow = openWindow
        return view
    }

    func updateNSView(_ nsView: WindowProbe, context: Context) {}

    final class WindowProbe: NSView {
        weak var browser: Browser?
        var openWindow: OpenWindowAction?
        private var observer: NSObjectProtocol?
        private var keyMonitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            observer = nil
            keyMonitor = nil
            if let window {
                window.tabbingMode = .disallowed
                if let browser {
                    browser.window = window
                    FileBrowserRequests.shared.attach(window, browser: browser, openWindow: openWindow)
                }
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseDown, .swipe]) { [weak self, weak window] event in
                    guard let self, let window, let browser = self.browser,
                          window.isKeyWindow, (event.window ?? NSApp.keyWindow) === window,
                          window.attachedSheet == nil else { return event }
                    switch event.type {
                    case .otherMouseDown:
                        guard event.buttonNumber == 3 || event.buttonNumber == 4 else { return event }
                        return browser.stepHistory(backward: event.buttonNumber == 3) ? nil : event
                    case .swipe:
                        guard event.deltaX != 0, abs(event.deltaX) > abs(event.deltaY) else { return event }
                        return browser.stepHistory(backward: event.deltaX < 0) ? nil : event
                    case .keyDown:
                        guard let openWindow = self.openWindow else { return event }
                        return browser.performShortcut(event, responder: window.firstResponder, openWindow: openWindow) ? nil : event
                    default:
                        return event
                    }
                }
                observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
                    [weak self, weak window] _ in MainActor.assumeIsolated {
                        if let window { FileBrowserRequests.shared.detach(window) }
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
