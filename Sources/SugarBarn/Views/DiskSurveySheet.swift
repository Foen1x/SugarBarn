import FileCore
import SwiftUI

struct DiskSurveyRequest: Identifiable {
    let id = UUID()
    let root: FileReference
}

extension Browser {
    func diskSurveyCommand() -> FileCommand {
        let directory = pane.resourceLibraryID == nil ? pane.directory : nil
        return FileCommand(title: "磁盘占用与重复文件…", icon: "internaldrive", reason: directory == nil ? "请打开实际目录" : nil) {
            guard let directory else { return }
            self.diskSurveyRequest = DiskSurveyRequest(root: FileReference(directory, follow: true))
        }
    }
}

struct DiskSurveySheet: View {
    private enum Section: String, CaseIterable, Identifiable {
        case folders = "文件夹占用", duplicates = "重复文件"
        var id: Self { self }
    }

    let browser: Browser
    let request: DiskSurveyRequest
    @Environment(\.dismiss) private var dismiss
    @State private var section = Section.folders
    @State private var includeHidden = false
    @State private var scope = ""
    @State private var survey: DiskSurvey?
    @State private var result: DiskSurvey.RemovalResult?
    @State private var keepers: [Int: Set<String>] = [:]
    @State private var generation = 0
    @State private var cancellation = CancellationFlag()
    @State private var scanning = true
    @State private var removing = false
    @State private var confirming = false
    @State private var showingIssues = false
    @State private var error: String?
    @State private var undoID: UUID?

    private var root: URL { request.root.location.url }
    private var removal: DiskSurvey.RemovalPreview? { survey?.removalPreview(keeping: keepers) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("磁盘占用与重复文件").font(.title2)
            Text(root.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Picker("显示", selection: $section) {
                    ForEach(Section.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).frame(width: 290)
                Spacer()
                Toggle("包括隐藏项", isOn: $includeHidden).disabled(removing)
                    .onChange(of: includeHidden) { _, _ in reload() }
                if scanning { Button("停止扫描") { cancellation.cancel(); scanning = false } }
                else { Button("重新扫描", action: reload).disabled(removing) }
            }
            if let result {
                removalResult(result)
            } else if let survey {
                if section == .folders { folderContents(survey) }
                else { duplicateContents(survey) }
            } else if scanning {
                ProgressView("正在统计目录并核验重复文件…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if error == nil {
                ContentUnavailableView("扫描已停止", systemImage: "pause.circle")
            } else {
                Spacer()
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if removing {
                    ProgressView().controlSize(.small)
                    Button("停止清理") { cancellation.cancel() }
                } else if let survey, !survey.issues.isEmpty {
                    Button("\(survey.issues.count) 个项目未纳入结果") { showingIssues.toggle() }
                        .popover(isPresented: $showingIssues) { issueList(survey.issues).frame(width: 470, height: 310) }
                }
                Spacer()
                if let undoID, browser.operations.undoAction?.id == undoID {
                    Button("撤销清理") { browser.operations.undo() }
                        .disabled(browser.operations.undoing || browser.operations.running)
                }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(removing)
                if section == .duplicates, let removal, result == nil {
                    Button("移入废纸篓 \(removal.count) 项…") { confirming = true }
                        .disabled(removing || removal.count == 0)
                }
            }
        }
        .padding(20)
        .frame(width: 810, height: 560)
        .task(id: generation) { await scan() }
        .onDisappear { cancellation.cancel() }
        .interactiveDismissDisabled(removing)
        .confirmationDialog("将 \(removal?.count ?? 0) 个重复文件移入废纸篓？", isPresented: $confirming) {
            Button("确认移入废纸篓", role: .destructive, action: remove)
            Button("取消", role: .cancel) {}
        } message: {
            Text("清空废纸篓后预计可释放 \(formattedSize(removal?.bytes ?? 0))。估算排除了共享数据块和硬链接。将逐项重新核对所选保留副本和待清理文件。")
        }
    }

    private func folderContents(_ survey: DiskSurvey) -> some View {
        let children = survey.children(of: scope)
        let current = survey.folders[scope]
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("上一级", systemImage: "arrow.up") {
                    scope = (scope as NSString).deletingLastPathComponent
                }.disabled(scope.isEmpty)
                Text(scope.isEmpty ? root.lastPathComponent : scope).lineLimit(1).textSelection(.enabled)
                Spacer()
                if let current {
                    Text("\(formattedSize(current.bytes)) · \(current.files) 个项目").monospacedDigit()
                }
            }
            if children.isEmpty {
                ContentUnavailableView("此目录没有可展开的子目录", systemImage: "folder")
            } else {
                List(children) { folder in
                    Button {
                        scope = folder.path
                    } label: {
                        HStack {
                            Label((folder.path as NSString).lastPathComponent, systemImage: "folder")
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                            ProgressView(value: Double(folder.bytes), total: max(1, Double(current?.bytes ?? 0)))
                                .frame(width: 145).accessibilityHidden(true)
                            Text(formattedSize(folder.bytes)).frame(width: 95, alignment: .trailing).monospacedDigit()
                            Text("\(folder.files) 项").frame(width: 65, alignment: .trailing).monospacedDigit()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(AppButtonStyle.plain)
                    .help(folder.path)
                }
            }
            Text("按文件报告的分配空间统计。硬链接计入一个路径，克隆文件的共享块可能计入多个路径。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func duplicateContents(_ survey: DiskSurvey) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if survey.groups.isEmpty {
                ContentUnavailableView("没有找到重复文件", systemImage: "checkmark.circle")
            } else {
                HStack {
                    Text("逐组选中要保留的副本").foregroundStyle(.secondary)
                    Spacer()
                    if let removal, removal.count > 0 {
                        Text("待清理 \(removal.count) 项 · 预计可回收 \(formattedSize(removal.bytes))").monospacedDigit()
                    }
                }.font(.caption)
                List {
                    ForEach(survey.groups) { group in
                        let retained = keepers[group.id]?.count ?? 0
                        let status = retained == 0 ? "尚未选择保留副本" : "保留 \(retained) 项"
                        SwiftUI.Section("\(group.copies.count) 个内容相同的文件 · 每个 \(formattedSize(group.bytes)) · \(status)") {
                            ForEach(group.copies) { copy in
                                Toggle(isOn: keeper(group.id, path: copy.path)) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(copy.path).lineLimit(1).truncationMode(.middle).help(copy.path)
                                        Text(copy.modified.formatted(date: .numeric, time: .shortened))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .accessibilityLabel("保留 \(copy.path)")
                                .accessibilityHint(copy.modified.formatted(date: .numeric, time: .shortened))
                            }
                        }
                    }
                }.listStyle(.inset).disabled(removing)
            }
        }
    }

    private func keeper(_ group: Int, path: String) -> Binding<Bool> {
        Binding(get: { keepers[group]?.contains(path) == true }, set: { required in
            if required { keepers[group, default: []].insert(path) }
            else { keepers[group]?.remove(path) }
        })
    }

    private func removalResult(_ result: DiskSurvey.RemovalResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(result.cancelled ? "已停止" : "清理完成") · \(result.removed.count) 项已移入废纸篓 · \(result.failures.count) 项失败")
                .font(.headline)
            issueList(result.failures)
        }
    }

    private func issueList(_ issues: [String: String]) -> some View {
        List(issues.keys.sorted(), id: \.self) { path in
            VStack(alignment: .leading, spacing: 3) {
                Text(path)
                Text(issues[path] ?? "").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func formattedSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func reload() {
        cancellation.cancel()
        cancellation = CancellationFlag()
        survey = nil
        result = nil
        undoID = nil
        keepers = [:]
        scope = ""
        error = nil
        scanning = true
        generation += 1
    }

    private func scan() async {
        let root = request.root
        let hidden = includeHidden
        let cancel = cancellation
        do {
            let value = try await Task.detached(priority: .userInitiated) {
                try DiskSurvey.scan(root: root, includeHidden: hidden, cancel: cancel)
            }.value
            guard !cancel.isCancelled, !Task.isCancelled else { return }
            survey = value
        } catch {
            if !cancel.isCancelled { self.error = error.localizedDescription }
        }
        if !cancel.isCancelled { scanning = false }
    }

    private func remove() {
        guard let survey else { return }
        removing = true
        let keeping = keepers
        let cancel = cancellation
        Task {
            defer { removing = false }
            do {
                let value = try await FileWorker.run {
                    try survey.removeDuplicates(keeping: keeping, cancel: cancel)
                }
                result = value
                undoID = browser.operations.recordUndo(value.removed, title: "撤销清理重复文件")
                if undoID != nil {
                    browser.operations.notice = OperationNotice(title: "已将 \(value.removed.count) 个重复文件移入废纸篓")
                }
                DirectoryChanges.shared.submit(DirectoryChange(paths: value.removed.map(\.original), immediate: true))
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
