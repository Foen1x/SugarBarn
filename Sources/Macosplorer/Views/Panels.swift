import AppKit
import FileCore
import SwiftUI
import UniformTypeIdentifiers

struct StackPanel: View {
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
                    .contextMenu {
                        Button("在来源目录显示") { if let url = item.location.availableURL { browser.locate(url) } }
                            .disabled(item.location.availableURL == nil)
                        Button("复制至…") { browser.transferStack(.copy, itemID: item.id) }
                            .disabled(item.location.availableURL == nil)
                        Button("移动至…") { browser.transferStack(.move, itemID: item.id) }
                            .disabled(item.location.availableURL == nil)
                        Button("重新定位…") { relocate(item) }
                        Button("移出暂存区") { browser.operations.removeFromStack(item.id) }
                    }
                }.listStyle(.plain)
            }
        }
        .buttonStyle(.borderless)
        .background(Color(nsColor: .controlBackgroundColor))
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            browser.operations.addToStack(files)
            return true
        }
    }

    private func relocate(_ item: StackItem) {
        let panel = NSOpenPanel()
        panel.message = "重新定位「\(item.location.name)」"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        if panel.runModal() == .OK, let url = panel.url { browser.operations.relocateStackItem(item.id, to: url) }
    }
}

struct TerminalPanel: View {
    let browser: Browser
    let terminal: FileTerminal

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "terminal").foregroundStyle(Color.accentColor)
                Text(terminal.exited ? "会话已结束" : terminal.directory.path)
                    .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    .help(terminal.directory.path)
                Spacer()
                Button("插入所选路径") { terminal.insert(browser.pane.selected.map(\.url)) }
                    .disabled(browser.pane.selected.isEmpty || terminal.exited)
                Menu {
                    Button("在文件列表中显示此目录") { browser.go(terminal.directory) }
                    Button("在此目录新开终端") { browser.showTerminal(new: true) }.disabled(browser.pane.directory == nil)
                    Button("关闭会话") { browser.closeTerminal() }
                    if browser.terminalSessions.count > 1 {
                        Divider()
                        ForEach(browser.terminalSessions) { session in
                            Button { browser.selectTerminal(session) } label: {
                                if session.id == terminal.id { Label(session.directory.path, systemImage: "checkmark") }
                                else { Text(session.directory.path) }
                            }
                        }
                    }
                } label: { Label("终端操作", systemImage: "ellipsis.circle").labelStyle(.iconOnly) }
                .menuStyle(.borderlessButton).fixedSize()
                Button("收起终端", systemImage: "chevron.down") { browser.showTerminal() }.labelStyle(.iconOnly)
            }.font(.caption).buttonStyle(.borderless).padding(.horizontal, 8).frame(height: 29)
            Divider()
            TerminalSurface(terminal: terminal).id(ObjectIdentifier(terminal))
        }
        .background(Color(nsColor: .textBackgroundColor))
    }
}

struct TaskPanel: View {
    let browser: Browser

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("任务中心").font(.headline)
                Spacer()
                Button("关闭") { browser.showingTasks = false }.keyboardShortcut(.cancelAction)
            }.padding(13)
            Divider()
            if browser.operations.jobs.isEmpty {
                Text("暂无文件传输任务").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(browser.operations.jobs) { job in
                    JobRow(browser: browser, job: job)
                }.listStyle(.plain)
            }
        }
        .frame(minWidth: 600, idealWidth: 680, minHeight: 330, idealHeight: 450)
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
                        Text(item.source.name)
                        Text(item.source.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        if let message = item.message { Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                    }
                    Spacer()
                    Text(item.state.rawValue).font(.caption).foregroundStyle(.secondary)
                    if let url = item.destination {
                        Button("定位") { browser.showingTasks = false; browser.locate(url) }.buttonStyle(.link)
                    } else {
                        Button("定位来源") {
                            if let url = item.source.availableURL { browser.showingTasks = false; browser.locate(url) }
                        }.buttonStyle(.link).disabled(item.source.availableURL == nil)
                    }
                }
                .padding(.vertical, 4)
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("\(job.kind.title) \(job.items.count) 项到 \(job.target.name)").font(.headline)
                    Spacer()
                    if job.running || job.scheduled { Button("取消") { browser.operations.cancel(job) } }
                    else if job.eligibleForRetry { Button("重试未完成项") { browser.operations.retry(job) } }
                }
                Text(job.target.availableURL?.path ?? job.target.url.path)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text(job.cancelled ? "已取消 · " + job.summary : job.scheduled ? "等待执行 · " + job.summary : job.summary)
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                if job.running {
                    let done = job.completed + job.skipped + job.failed
                    let part = job.itemSize > 0 ? min(0.99, Double(job.bytes) / Double(job.itemSize)) : 0
                    ProgressView(value: min(Double(job.items.count), Double(done) + part), total: Double(max(1, job.items.count)))
                        .accessibilityLabel("已完成 \(job.completed) 项，共 \(job.items.count) 项")
                    if job.bytes > 0 { Text(ByteCountFormatter.string(fromByteCount: job.bytes, countStyle: .file)).font(.caption2) }
                }
            }
        }.padding(.vertical, 6)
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
                Button("选择打开方式…") { dismiss(); browser.openWith(entry) }.disabled(entry.browsable)
                Button("打开") { dismiss(); browser.open([entry]) }
                Spacer()
                Button("关闭") { dismiss(); browser.focusOrReport(.files) }.keyboardShortcut(.cancelAction)
            }
        }.padding(17).frame(width: 470)
    }
}
