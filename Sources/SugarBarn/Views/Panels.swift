import AppKit
import FileCore
import SwiftUI
import UniformTypeIdentifiers

struct StackPanel: View {
    @Environment(\.appTheme) private var theme
    let browser: Browser
    private var entries: [StackItem] { browser.operations.stack }

    var body: some View {
        let _ = browser.library.volumeRevision
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Label("暂存区 · \(entries.count) 项", systemImage: "tray.full").font(.headline)
                Spacer()
                Button("复制至…") { browser.transferStack(.copy) }.disabled(entries.isEmpty)
                Button("移动至…") { browser.transferStack(.move) }.disabled(entries.isEmpty)
                Button("清空引用") { browser.operations.clearStack() }.disabled(entries.isEmpty)
                Button("收起暂存区", systemImage: "chevron.down") { browser.toggleStack() }.labelStyle(.iconOnly)
            }.padding(8)
            Divider()
            if entries.isEmpty {
                Text("把要一起处理的文件拖到这里，原件保留在原处。")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(entries) { item in
                    HStack {
                        let offline = item.location.availableURL == nil
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.location.name).lineLimit(1)
                                Text(offline ? "\(item.location.volume?.name ?? item.location.name) · 离线" : item.location.url.deletingLastPathComponent().path)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        } icon: { Image(systemName: "doc") }
                        Spacer()
                        if let reason = item.reason { Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(reason) }
                        Button("从暂存区移除", systemImage: "minus.circle") { browser.operations.removeFromStack(item.id) }.labelStyle(.iconOnly)
                    }
                    .onDrag {
                        NSItemProvider(object: item.location.url as NSURL)
                    }
                    .modifier(KeyboardContextMenu { browser.configuredMenu(.stack, defaults: browser.stackMenu(item)) })
                }.listStyle(.plain)
            }
        }
        .buttonStyle(AppButtonStyle.borderless)
        .background(theme.controlColor)
        .background(StackDropRegion(browser: browser))
        .onDrop(of: [FileDragSelection.stackType, UTType.fileURL.identifier], delegate: StackDrop(browser: browser))
    }

}

@MainActor
private struct StackDrop: DropDelegate {
    let browser: Browser

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        if info.hasItemsConforming(to: [FileDragSelection.stackType]) { return browser.acceptStackDrag() }
        let providers = info.itemProviders(for: [UTType.fileURL])
        guard !providers.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                if let url = await fileURL(from: provider), url.isFileURL { urls.append(url) }
            }
            if !urls.isEmpty { browser.operations.addToStack(urls) }
        }
        return true
    }

    private func fileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}

private struct StackDropRegion: NSViewRepresentable {
    let browser: Browser

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { browser.stackDropView = view }
}

extension Browser {
    func stackMenu(_ item: StackItem) -> MenuParts {
        let reason = item.location.availableURL == nil ? "来源已离线" : nil
        return MenuParts(primary: [
            FileCommand(title: "在来源目录显示", icon: "scope", key: "locate", reason: reason) {
                if let url = item.location.availableURL { self.locate(url) }
            }.validating([item.reference]),
            FileCommand(title: "复制至…", icon: "document.on.document", key: "copyTo", reason: reason) { self.transferStack(.copy, itemID: item.id) },
            FileCommand(title: "移动至…", icon: "arrow.right", key: "moveTo", reason: reason) { self.transferStack(.move, itemID: item.id) },
            FileCommand(title: "重新定位…", icon: "folder", key: "relocate") { self.relocate(item) },
            FileCommand(title: "移出暂存区", icon: "minus.circle", key: "removeStack") { self.operations.removeFromStack(item.id) }
        ])
    }

    private func relocate(_ item: StackItem) {
        let panel = NSOpenPanel()
        panel.message = "重新定位「\(item.location.name)」"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        if panel.runModal() == .OK, let url = panel.url { self.operations.relocateStackItem(item.id, to: url) }
    }
}

struct TerminalPanel: View {
    @Environment(\.appTheme) private var theme
    let browser: Browser
    let terminal: FileTerminal

    var body: some View {
        let urls = browser.pane.selected.map(\.url)
        let remote = browser.pane.remoteLocation.map { RemoteDrag(location: $0, paths: Array(browser.pane.remoteSelection)) }
        let issue = remote.map { terminal.insertionIssue(for: $0) } ?? terminal.insertionIssue(for: urls)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "terminal").foregroundStyle(theme.accentColor)
                Text(terminal.exited ? "会话已结束" : terminal.displayDirectory)
                    .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    .help(terminal.displayDirectory)
                Spacer()
                Button {
                    if let remote { terminal.insertRemote(remote) }
                    else { terminal.insert(urls) }
                } label: {
                    if browser.workspaceModules.placement(of: .terminal) == .none { Text("插入所选路径") }
                    else { Label("插入所选路径", systemImage: "text.insert").labelStyle(.iconOnly) }
                }
                    .disabled(issue != nil)
                    .help(issue ?? "插入所选路径")
                Menu {
                    Button("在文件列表中显示此目录") { browser.showTerminalLocation(terminal) }
                    Button("在此目录新开终端") { browser.showTerminal(new: true) }
                        .disabled(browser.pane.directory == nil && browser.pane.remoteLocation == nil)
                    Button("关闭会话") { browser.closeTerminal() }
                    if browser.terminalSessions.count > 1 {
                        Divider()
                        ForEach(browser.terminalSessions) { session in
                            Button { browser.selectTerminal(session) } label: {
                                if session.id == terminal.id { Label(session.displayDirectory, systemImage: "checkmark") }
                                else { Text(session.displayDirectory) }
                            }
                        }
                    }
                } label: { Label("终端操作", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
                .menuStyle(.borderlessButton).fixedSize()
                Button("收起终端", systemImage: "chevron.down") { browser.showTerminal() }.labelStyle(.iconOnly)
            }.font(.caption).buttonStyle(AppButtonStyle.borderless).padding(.horizontal, 8).frame(height: 29)
            Divider()
            TerminalSurface(terminal: terminal, focusOnMount: browser.focusTarget == .terminal).id(ObjectIdentifier(terminal))
        }
        .background(theme.surfaceColor)
    }
}

struct TaskPanel: View {
    let browser: Browser
    @Environment(\.appTheme) private var theme
    @State private var savingRemoteAction = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("任务中心").font(.headline)
                Text(browser.operations.queueStatus)
                    .font(.caption).foregroundStyle(.secondary)
                if RemoteTransfers.shared.activeID != nil {
                    Text("远程传输中").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                let paused = browser.operations.pauseRequested
                Button("保存为可复用动作…") { savingRemoteAction = true }
                    .disabled(!RemoteTransfers.shared.items.contains(where: \.verifiedForReuse))
                Button(paused ? "继续队列" : "暂停队列") {
                    browser.operations.setPaused(!paused)
                    RemoteTransfers.shared.setPaused(!paused)
                }
                Button("关闭") { browser.showingTasks = false }.keyboardShortcut(.cancelAction)
            }.padding(13)
            Divider()
            if let issue = RemoteTransfers.shared.notice {
                Text(issue).font(.caption).textSelection(.enabled).padding(10)
            }
            if browser.operations.jobs.isEmpty && RemoteTransfers.shared.items.isEmpty {
                Text("暂无文件传输任务").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(browser.operations.orderedJobs) { job in JobRow(browser: browser, job: job) }
                    if !RemoteTransfers.shared.items.isEmpty {
                        Section("远程传输") {
                            ForEach(RemoteTransfers.shared.items.reversed()) { item in RemoteTransferRow(item: item, browser: browser) }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(theme == .standard ? .automatic : .hidden)
            }
        }
        .frame(minWidth: 600, idealWidth: 680, minHeight: 330, idealHeight: 450)
        .background(theme.palette == nil ? Color.clear : theme.surfaceColor)
        .sheet(isPresented: $savingRemoteAction) { SaveRemoteActionSheet() }
    }
}

private struct RemoteTransferRow: View {
    let item: RemoteFileTask
    let browser: Browser
    @State private var showingReview = false
    private var queue: RemoteTransfers { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(item.title + " · " + item.kind.title + " · " + item.name,
                      systemImage: item.direction == .upload ? "arrow.up.to.line" : "arrow.down.to.line")
                Spacer()
                Text(item.state.rawValue).foregroundStyle(.secondary)
                if queue.activeID == item.id || queue.isScheduled(item.id) {
                    Button("停止") { queue.cancel(item.id) }
                } else if item.needsWork {
                    Button("核对后重试…") { showingReview = true }
                }
            }
            let host = "\(item.connectionPeer.account)@\(item.connectionPeer.host):\(item.connectionPeer.port)"
            let source = item.direction == .upload ? item.local.url.path : host + " · " + item.remote.absolute
            let target = item.direction == .upload
                ? host + " · " + (item.remoteDestination ?? item.remote).absolute
                : (item.localDestination ?? item.local.url.appendingPathComponent(item.remote.name)).path
            Text(source + " → " + target).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                .help(source + " → " + target)
            if let actionName = item.actionName { Text("远程动作 · " + actionName).foregroundStyle(.secondary) }
            if queue.activeID == item.id { Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: item.bytes), countStyle: .file)) }
            if let reason = item.reason { Text(reason).textSelection(.enabled) }
            if let destination = item.localDestination, item.state == .completed {
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([destination]) }
            }
        }
        .font(.caption).padding(.vertical, 4)
        .sheet(isPresented: $showingReview) {
            RemoteTransferReview(item: item, browser: browser)
        }
    }
}

private struct RemoteTransferReview: View {
    let item: RemoteFileTask
    let browser: Browser
    @Environment(\.dismiss) private var dismiss
    @State private var locating = false
    @State private var lookupError: String?
    @State private var lookup: Task<Void, Never>?
    @State private var checked: RemoteFileTask?

    private var target: RemotePath { item.remoteDestination ?? item.remote }
    private var local: URL {
        item.direction == .upload ? item.local.url : item.localDestination ?? item.local.url.appendingPathComponent(item.remote.name)
    }

    var body: some View {
        let host = "\(item.connectionPeer.account)@\(item.connectionPeer.host):\(item.connectionPeer.port)"
        let remote = item.direction == .upload && item.didPublish ? target : item.remote
        let requested = item.direction == .download && !item.didPublish
            ? item.local.url.appendingPathComponent(item.remote.name) : local
        let issue = RemoteTransfers.shared.retryIssue(item)
        VStack(alignment: .leading, spacing: 12) {
            Text(item.title + " · " + item.name).font(.headline)
            LabeledContent("来源", value: item.direction == .upload ? local.path : host + " · " + remote.absolute)
                .textSelection(.enabled)
            LabeledContent("目标", value: item.direction == .upload ? host + " · " + remote.absolute : requested.path)
                .textSelection(.enabled)
            if item.direction == .upload && remote != target {
                LabeledContent("上次选择的目标", value: target.absolute).textSelection(.enabled)
            } else if requested != local {
                LabeledContent("上次选择的目标", value: local.path).textSelection(.enabled)
            }
            if let reason = item.reason { Text(reason).textSelection(.enabled) }
            if let issue { Text(issue).foregroundStyle(.secondary).textSelection(.enabled) }
            if let lookupError { Text(lookupError).foregroundStyle(.red).textSelection(.enabled) }
            if item.kind == .move && !item.didPublish {
                Text("目标写入并核验后会移除来源。").font(.caption)
            }
            HStack {
                Button("定位本机项目") { revealLocal() }
                    .disabled(item.local.availableURL == nil)
                if item.legacy == true {
                    Button("复制远程路径") { browser.copyText(remote.absolute) }
                } else {
                    Button("定位远程项目") { revealRemote(remote) }.disabled(locating)
                }
                if RemoteTransfers.shared.canChooseNewDownloadDestination(item) {
                    Button("另选下载目录…", action: chooseNewDestination).disabled(locating)
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("重试") {
                    if RemoteTransfers.shared.retry(item.id, checked: checked) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(issue != nil || locating || (item.needsActionSourceCheck && checked == nil))
            }
        }.padding(20).frame(width: 660)
            .task {
                guard item.needsActionSourceCheck, issue == nil else { return }
                do { checked = try await RemoteTransfers.shared.prepareRetry(item) }
                catch { if !Task.isCancelled { lookupError = error.localizedDescription } }
            }
            .onDisappear { lookup?.cancel() }
    }

    private func chooseNewDestination() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "下载"
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        guard browser.canWrite(directory) else {
            lookupError = "请选择可写的下载目录。"
            return
        }
        locating = true
        lookupError = nil
        lookup = Task {
            defer { locating = false }
            do {
                try await RemoteTransfers.shared.retryDownload(item, to: directory)
                dismiss()
            } catch {
                if !Task.isCancelled { lookupError = error.localizedDescription }
            }
        }
    }

    private func revealLocal() {
        guard let url = item.local.availableURL else { return }
        let location = item.direction == .upload ? url : url.appendingPathComponent(local.lastPathComponent)
        if FileManager.default.fileExists(atPath: location.path) {
            NSWorkspace.shared.activateFileViewerSelecting([location])
        } else {
            NSWorkspace.shared.open(location.deletingLastPathComponent())
        }
    }

    private func revealRemote(_ path: RemotePath) {
        locating = true
        lookupError = nil
        let pane = browser.pane
        lookup = Task {
            defer { locating = false }
            do {
                guard let mapping = browser.library.remoteMappings.first(where: { $0.id == item.mappingID && $0.enabled }),
                      mapping.connectionID == item.connectionID, mapping.remoteRoot == item.mappingRoot else {
                    throw FileProblem("原远程映射已变更或移除。")
                }
                let transport = try await RemoteSessions.shared.connect(mapping, reason: .explicit)
                guard transport.endpoint.peer == item.connectionPeer else { throw FileProblem("原远程端点已变更。") }
                try Task.checkCancellation()
                let parent = path.parent() ?? path
                browser.openRemoteAddress(parent, mapping: mapping, paneID: pane.id)
                pane.remoteSelection = [path]
                dismiss()
                browser.showingTasks = false
            } catch {
                if !Task.isCancelled { lookupError = error.localizedDescription }
            }
        }
    }
}

private struct JobRow: View {
    let browser: Browser
    let job: TransferJob
    @State private var expanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(job.items) { item in
                HStack(alignment: .top) {
                    Image(systemName: icon(item.state)).frame(width: 15)
                        .foregroundStyle(item.state == .failed ? .red : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.displayName)
                        Text(item.source.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        if let message = item.message { Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                    }
                    Spacer()
                    Text(item.state.rawValue).font(.caption).foregroundStyle(.secondary)
                    if let url = item.destination {
                        Button("定位") { browser.showingTasks = false; browser.locate(url) }.buttonStyle(AppButtonStyle.link)
                    } else {
                        Button("定位来源") {
                            if let url = item.source.availableURL { browser.showingTasks = false; browser.locate(url) }
                        }.buttonStyle(AppButtonStyle.link).disabled(item.source.availableURL == nil)
                    }
                }
                .padding(.vertical, 4)
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("\(job.title) \(job.items.count) 项到 \(job.target.name)").font(.headline)
                    Spacer()
                    if job.scheduled {
                        reorderButton("提前执行", icon: "arrow.up", offset: -1)
                        reorderButton("延后执行", icon: "arrow.down", offset: 1)
                    }
                    if job.running || job.scheduled { Button("取消") { browser.operations.cancel(job) } }
                    else if job.eligibleForRetry { Button("重试未完成项") { browser.operations.retry(job) } }
                    if job.eligibleForRetry, job.needsArchivePreparation, job.archive?.acceptsPassword == true {
                        Button("更改密码并重试…", action: retryWithPassword)
                    }
                    if job.canDiscardPreparation {
                        Button(job.staging == nil ? "丢弃归档任务" : "丢弃暂存内容") { browser.operations.discardPreparation(job) }
                    }
                }
                Text(job.target.availableURL?.path ?? job.target.url.path)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text(job.cancelled ? "已取消 · " + job.summary : job.scheduled ? "等待执行 · " + job.summary : job.summary)
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                if job.running {
                    let done = job.completed + job.skipped + job.failed
                    let part = job.currentItem != nil && job.itemSize > 0
                        ? min(0.99, Double(job.bytes) / Double(job.itemSize)) : 0
                    if job.needsArchivePreparation && job.currentItem != nil {
                        ProgressView(job.title + " · 正在准备")
                    } else {
                        ProgressView(value: min(Double(job.items.count), Double(done) + part), total: Double(max(1, job.items.count)))
                            .accessibilityLabel("已完成 \(job.completed) 项，共 \(job.items.count) 项")
                    }
                    if job.bytes > 0 { Text(ByteCountFormatter.string(fromByteCount: job.bytes, countStyle: .file)).font(.caption2) }
                }
            }
        }.buttonStyle(AppButtonStyle.borderless).padding(.vertical, 6)
    }

    private func reorderButton(_ title: String, icon: String, offset: Int) -> some View {
        Button(title, systemImage: icon) { browser.operations.reorder(job, offset: offset) }
            .labelStyle(.iconOnly).buttonStyle(AppButtonStyle.borderless).help(title)
            .disabled(!browser.operations.canReorder(job, offset: offset))
    }

    private func retryWithPassword() {
        let alert = NSAlert()
        alert.messageText = "更改归档密码"
        alert.informativeText = job.items.first?.source.name ?? ""
        alert.addButton(withTitle: "重试")
        alert.addButton(withTitle: "取消")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "归档密码"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            browser.operations.retryArchive(job, password: field.stringValue)
        }
    }

    private func icon(_ state: TransferItem.State) -> String {
        switch state {
        case .completed: "checkmark.circle"
        case .skipped: "arrow.right.circle"
        case .failed: "exclamationmark.circle"
        case .waiting: "clock"
        case .copying: "arrow.triangle.2.circlepath"
        }
    }
}

struct InformationPanel: View {
    let browser: Browser
    let entry: FileEntry
    @Environment(\.dismiss) private var dismiss
    @State private var applicationRequest: OpenApplicationRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Image(nsImage: IconCache.icon(for: entry)).resizable().frame(width: 38, height: 38)
                Text(entry.name).font(.headline).textSelection(.enabled)
            }
            Form {
                LabeledContent("类型", value: entry.type)
                LabeledContent("大小", value: entry.sizeLabel)
                LabeledContent("修改时间", value: entry.modified?.formatted() ?? "—")
                LabeledContent("位置", value: entry.url.path)
            }.textSelection(.enabled)
            HStack {
                Button("选择本次打开方式…") {
                    applicationRequest = OpenApplicationRequest(entry: entry, setsDefault: false)
                }.disabled(entry.browsable)
                Button("打开") { dismiss(); browser.open([entry]) }
                Spacer()
                Button("关闭") { dismiss(); browser.focusOrReport(.files) }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(17).frame(width: 470)
        .sheet(item: $applicationRequest) { OpenApplicationSheet(browser: browser, request: $0) }
    }
}
