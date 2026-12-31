import FileCore
import SwiftUI

extension Browser {
    func directorySyncCommand() -> FileCommand {
        let left = tab.left.directory
        let right = tab.right?.directory
        let issue: String?
        if !tab.split { issue = "需要双窗格" }
        else if tab.left.resourceLibraryID != nil || tab.right?.resourceLibraryID != nil { issue = "需要打开两个实际目录" }
        else if left == nil || right == nil { issue = "需要两个可访问的目录" }
        else if left?.path == right?.path { issue = "两侧为同一目录" }
        else { issue = nil }
        return FileCommand(title: "镜像与双向同步…", icon: "arrow.triangle.2.circlepath", reason: issue) {
            guard let left, let right else { return }
            self.syncRequest = ComparisonRequest(left: FileReference(left, follow: true), right: FileReference(right, follow: true))
        }
    }
}

struct DirectorySyncSheet: View {
    let browser: Browser
    let request: ComparisonRequest
    @Environment(\.dismiss) private var dismiss
    @State private var mode = DirectorySync.Mode.bidirectional
    @State private var preview: DirectorySync?
    @State private var selected: [String: DirectorySync.Action] = [:]
    @State private var generation = 0
    @State private var cancel = CancellationFlag()
    @State private var running = false
    @State private var error: String?
    @State private var report: DirectorySync.Report?
    @State private var showingConfirmation = false

    private var history: URL {
        SugarBarnStorage.url(for: "DirectorySync", directoryHint: .isDirectory)
    }

    private var destructiveCount: Int {
        guard let preview else { return 0 }
        return preview.rows.count { row in
            selected[row.path].map { preview.isDestructive(row, action: $0) } == true
        }
    }

    private var leftWritable: Bool { request.left.location.availableURL.map(browser.canWrite) == true }
    private var rightWritable: Bool { request.right.location.availableURL.map(browser.canWrite) == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("镜像与双向同步").font(.title2)
            LabeledContent("左侧", value: request.left.location.url.path).textSelection(.enabled)
            LabeledContent("右侧", value: request.right.location.url.path).textSelection(.enabled)
            Picker("同步方式", selection: $mode) {
                ForEach(DirectorySync.Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(running)
            .onChange(of: mode) { _, _ in restart() }
            if let report {
                resultView(report)
            } else if let preview {
                previewView(preview)
            } else if error == nil {
                ProgressView("正在读取并校验两侧文件…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
            }
            if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack(spacing: 12) {
                if running {
                    ProgressView().controlSize(.small)
                    Button("停止同步") { cancel.cancel() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("重新预览", action: restart)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(running)
                if let preview, report == nil {
                    Button(executeTitle(preview)) {
                        if destructiveCount > 0 { showingConfirmation = true }
                        else { execute(preview, allowRemoval: false) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(running || (selected.isEmpty && !preview.rows.isEmpty))
                }
            }
        }
        .padding(20)
        .frame(width: 830, height: 560)
        .interactiveDismissDisabled(running)
        .task(id: generation) { await readPreview() }
        .onDisappear { cancel.cancel() }
        .confirmationDialog("移入废纸篓或替换 \(destructiveCount) 项？", isPresented: $showingConfirmation) {
            Button("确认并执行同步", role: .destructive) {
                if let preview { execute(preview, allowRemoval: true) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将处理预览中「删除及类型替换」分组内已选中的项目。替换目录时，其全部内容会一并移入废纸篓。")
        }
    }

    private func executeTitle(_ preview: DirectorySync) -> String {
        selected.isEmpty && preview.rows.isEmpty ? "记录当前同步状态" : "执行 \(selected.count) 项"
    }

    private func previewView(_ preview: DirectorySync) -> some View {
        let rows = preview.rows
        let destructive = rows.filter { row in
            (selected[row.path] ?? row.action).map { preview.isDestructive(row, action: $0) } == true
        }
        let destructivePaths = Set(destructive.map(\.path))
        let transfers = rows.filter { !destructivePaths.contains($0.path) && $0.action != nil }
        let conflicts = rows.filter { !destructivePaths.contains($0.path) && $0.action == nil }
        let state = preview.lastSync.map { "上次记录 \($0.formatted(date: .numeric, time: .shortened))" }
            ?? (preview.mode == .bidirectional ? "首次同步。两侧已有且不同的项目需要选择保留版本。" : "首次同步。")
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(state).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("勾选复制和更新") {
                    for row in transfers where row.issue == nil {
                        if let action = row.action, writable(action.target) { selected[row.path] = action }
                    }
                }.disabled(running || transfers.isEmpty)
                Button("清空勾选") { selected.removeAll() }.disabled(running || selected.isEmpty)
            }
            if rows.isEmpty {
                ContentUnavailableView("两侧已一致", systemImage: "checkmark.circle")
            } else {
                List {
                    if !transfers.isEmpty {
                        Section("复制和更新") { ForEach(transfers) { itemView($0) } }
                    }
                    if !destructive.isEmpty {
                        Section {
                            ForEach(destructive) { itemView($0, in: preview) }
                        } header: {
                            Text("删除及类型替换")
                        } footer: {
                            Text("删除目录前需一并选择全部子项。整目录的类型替换会处理该目录及其全部内容。")
                        }
                    }
                    if !conflicts.isEmpty {
                        Section("需要选择版本") { ForEach(conflicts) { itemView($0) } }
                    }
                }.listStyle(.inset).disabled(running)
            }
        }
    }

    private func itemView(_ row: DirectorySync.Row, in preview: DirectorySync? = nil) -> some View {
        HStack {
            if let action = row.action {
                Toggle(row.rightPath.map { row.path + " ↔ " + $0 } ?? row.path, isOn: Binding(
                    get: { selected[row.path] != nil },
                    set: { enabled in
                        selected[row.path] = enabled ? action : nil
                        if enabled, case .remove(let side) = action, row.version(on: side)?.directory == true {
                            for child in preview?.rows ?? [] where child.path.hasPrefix(row.path + "/")
                                && child.action == action && child.issue == nil {
                                selected[child.path] = action
                            }
                        }
                    }
                )).disabled(row.issue != nil || !writable(action.target))
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.rightPath.map { row.path + " ↔ " + $0 } ?? row.path)
                    Text("左侧 \(versionLabel(row.left)) · 右侧 \(versionLabel(row.right))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let reason = row.issue {
                Text(reason).foregroundStyle(.secondary)
            } else if let action = row.action {
                Text(writable(action.target) ? actionLabel(action, row: row) : "\(action.target.rawValue)只读")
                    .foregroundStyle(.secondary)
            } else {
                Menu(selected[row.path].map { actionLabel($0, row: row) } ?? "选择版本…") {
                    ForEach(DirectorySync.Side.allCases) { side in
                        let action = row.resolution(taking: side)
                        Button(side.rawValue + " · " + actionLabel(action, row: row)) { selected[row.path] = action }
                            .disabled(!writable(action.target))
                    }
                    Button("暂不处理") { selected[row.path] = nil }
                }.fixedSize().accessibilityLabel("为 \(row.path) 选择版本")
            }
        }
        .font(.callout)
        .help(row.path)
    }

    private func actionLabel(_ action: DirectorySync.Action, row: DirectorySync.Row) -> String {
        guard case .copy = action else { return action.title }
        guard let current = row.version(on: action.target) else { return action.title + " · 新增" }
        if row.replacesType || row.replacesCaseVariant {
            let scope = current.directory ? "原目录及 \(current.descendants) 个子项" : "原文件"
            return action.title + " · 替换，\(scope)移入废纸篓"
        }
        if row.rightPath != nil { return action.title + " · 更改名称大小写" }
        return action.title + (current.directory ? " · 更新目录权限" : " · 覆盖同名项目")
    }

    private func versionLabel(_ version: DirectorySync.Version?) -> String {
        guard let version else { return "缺失" }
        let size = version.directory ? "目录，\(version.descendants) 个子项" : ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file)
        return size + "，" + version.modified.formatted(date: .numeric, time: .shortened)
    }

    private func writable(_ side: DirectorySync.Side) -> Bool { side == .left ? leftWritable : rightWritable }

    private func resultView(_ report: DirectorySync.Report) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(report.cancelled ? "已停止" : "同步结束") · \(report.completed.count) 项完成 · \(report.failures.count) 项失败")
                .font(.headline)
            List(report.failures.keys.sorted(), id: \.self) { path in
                VStack(alignment: .leading) {
                    Text(path)
                    Text(report.failures[path] ?? "").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func restart() {
        cancel.cancel()
        cancel = CancellationFlag()
        preview = nil
        report = nil
        selected = [:]
        error = nil
        generation += 1
    }

    private func readPreview() async {
        let request = request
        let mode = mode
        let history = history
        let token = cancel
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try DirectorySync.preview(left: request.left, right: request.right, mode: mode, history: history, cancel: token)
            }.value
            guard !token.isCancelled, !Task.isCancelled else { return }
            preview = result
        } catch {
            if !token.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func execute(_ preview: DirectorySync, allowRemoval: Bool) {
        if let invalid = selected.values.first(where: { !writable($0.target) }) {
            error = "\(invalid.target.rawValue)目录现已离线或只读，请重试。"
            return
        }
        running = true
        error = nil
        let checked = selected
        let token = cancel
        Task {
            defer { running = false }
            do {
                report = try await FileWorker.run {
                    try preview.apply(checked, confirmRemovals: allowRemoval, cancel: token)
                }
            } catch is CancellationError {
                restart()
            } catch {
                self.error = error.localizedDescription
            }
            let roots = [request.left.location, request.right.location].map { $0.availableURL ?? $0.url }
            DirectoryChanges.shared.submit(DirectoryChange(roots: Set(roots), immediate: true))
        }
    }
}
