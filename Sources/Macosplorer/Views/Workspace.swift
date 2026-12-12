import AppKit
import FileCore
import SwiftUI

struct Workspace: View {
    let movedTab: UUID?
    @State private var browser = Browser()
    @Environment(\.openWindow) private var openWindow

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
                    fileArea
                    if browser.bottom == .stack { StackPanel(browser: browser).frame(minHeight: 130, idealHeight: 190) }
                    if browser.bottom == .terminal, let terminal = browser.terminal {
                        TerminalPanel(browser: browser, terminal: terminal).frame(minHeight: 145, idealHeight: 205)
                    }
                }
                Divider()
                statusBar
            }
            .frame(minWidth: 455, maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
        }
        .frame(minWidth: 630, minHeight: 420)
        .background(Color(nsColor: .windowBackgroundColor))
        .focusedSceneValue(\.browser, browser)
        .task(id: movedTab) { browser.acceptMovedTab(movedTab) }
        .onChange(of: browser.library.volumeRevision) { _, _ in browser.refreshVolumes() }
        .onChange(of: browser.settings.hidden) { _, _ in browser.updateHidden() }
        .onChange(of: browser.operations.revision) { _, _ in browser.refreshAll() }
        .background(WindowLifecycle(browser: browser))
        .sheet(isPresented: Binding(get: { browser.showingTasks }, set: { browser.showingTasks = $0 })) {
            TaskPanel(browser: browser)
        }
        .sheet(item: Binding(get: { browser.info }, set: { browser.info = $0 })) { entry in
            InformationPanel(browser: browser, entry: entry)
        }
    }

    private var tabBar: some View {
        HStack(spacing: 5) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(browser.tabs) { tab in
                        HStack(spacing: 4) {
                            Button { browser.activateTab(tab) } label: {
                                Label(tab.label, systemImage: tab.split ? "rectangle.split.2x1" : tab.left.isHome ? "house" : "folder")
                                    .font(.system(size: 12, weight: tab.id == browser.activeID ? .semibold : .regular))
                                    .lineLimit(1).frame(minWidth: 57, maxWidth: 150, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .help(tab.left.location?.url.path ?? "主页")
                            .accessibilityAddTraits(tab.id == browser.activeID ? .isSelected : [])
                            Button("关闭 \(tab.label)", systemImage: "xmark") { browser.closeTab(tab) }
                                .labelStyle(.iconOnly).font(.system(size: 9)).buttonStyle(.plain)
                        }
                        .padding(.vertical, 6).padding(.horizontal, 8)
                        .background(tab.id == browser.activeID ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor).opacity(0.6),
                                    in: RoundedRectangle(cornerRadius: 5))
                        .contextMenu {
                            Button("复制标签") { browser.duplicateTab(tab) }
                            Button("移动到新窗口") { browser.moveTab(tab, open: openWindow) }
                            Button("关闭其他标签") {
                                for other in browser.tabs where other.id != tab.id { browser.closeTab(other) }
                            }.disabled(browser.tabs.count == 1)
                            Button("关闭标签") { browser.closeTab(tab) }
                        }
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
            Text("\(pane.rows.count) 项 · 已选 \(pane.selection.count) 项").monospacedDigit()
                .accessibilityLabel("\(browser.tab.split ? browser.tab.onRight ? "右窗格" : "左窗格" : "文件列表")，\(pane.rows.count) 项，已选 \(pane.selection.count) 项")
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
                .disabled(pane.directory == nil && browser.terminal == nil)
                .help("显示或收起终端 \(browser.settings.terminalShortcut.rawValue)")
            let taskCount = browser.operations.jobs.filter { $0.running || $0.scheduled || $0.failed > 0 }.count
            Button(taskCount > 0 ? "任务 \(taskCount)" : "任务中心", systemImage: "list.bullet.rectangle") {
                browser.showingTasks = true
            }
        }
        .font(.caption).buttonStyle(.borderless).padding(.horizontal, 9).frame(height: 30)
        .background(.bar)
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
                    Text(pane.location?.name ?? "主页").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text(pane.directory?.path ?? pane.location?.url.path ?? "").font(.caption).foregroundStyle(.secondary)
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
            if pane.isHome { HomePanel(browser: browser, pane: pane) }
            else { listing }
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
            if !pane.query.isEmpty {
                HStack(spacing: 8) {
                    if pane.searching { ProgressView().controlSize(.small) }
                    Text(pane.searchStopped ? "搜索已取消" : pane.isSearch ? "递归搜索 · \(pane.rows.count) 项" : "筛选本层 · \(pane.rows.count) 项")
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
                            search: pane.isSearch, sort: pane.sort, ascending: pane.ascending, visibleColumns: pane.visibleColumns,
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
                } else if pane.rows.isEmpty && !pane.query.isEmpty && !pane.searching {
                    VStack(spacing: 9) {
                        Text("没有匹配项目").font(.headline)
                        HStack {
                            Button(pane.scope == .recursive ? "筛选本层" : "搜索子文件夹") {
                                pane.applySearch(pane.filter, scope: pane.scope == .recursive ? .current : .recursive)
                            }
                            Button("清除条件") { pane.applySearch(""); browser.focus(.files) }
                        }
                    }.padding()
                } else if pane.rows.isEmpty {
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
                    [weak self] _ in MainActor.assumeIsolated { self?.browser?.closeAllTerminals() }
                }
            }
        }
        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        }
    }
}
