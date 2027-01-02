import AppKit
import FileCore
import SwiftUI

struct DeveloperToolRequest: Identifiable {
    enum Tool {
        case git(FileReference)
        case checksum([FileReference])
        case diff([DiffEndpoint])
    }

    let id = UUID()
    let tool: Tool
}

extension Browser {
    func addingDeveloperTools(to defaults: MenuParts, pane: Pane, entries: [FileEntry]) -> MenuParts {
        guard pane.remoteLocation == nil else { return defaults }
        var parts = defaults
        parts.makeOptional = { [weak self, weak pane] keys in
            guard let self, let pane, pane.remoteLocation == nil else { return [] }
            let refs = entries.map { FileReference($0.url) }
            return keys.compactMap { key in
                let command: FileCommand
                switch key {
                case "gitStatus":
                    let root = entries.isEmpty ? pane.directory : nil
                    command = self.gitStatusCommand(pane: pane, entries: entries)
                        .validating(root.map { [FileReference($0, follow: true)] } ?? [])
                case "checksum": command = self.checksumCommand(pane: pane, entries: entries)
                case "externalDiff": command = self.externalDiffCommand(pane: pane, entries: entries)
                default: return nil
                }
                return command.validating(refs)
            }
        }
        return parts
    }

    func gitStatusCommand() -> FileCommand { gitStatusCommand(pane: pane, entries: []) }

    func gitStatusCommand(pane: Pane, entries: [FileEntry]) -> FileCommand {
        let roots = Set(entries.map { ($0.browsable ? $0.url : $0.url.deletingLastPathComponent()).standardizedFileURL })
        let directory = roots.isEmpty ? (pane.resourceLibraryID == nil ? pane.directory : nil) : roots.first
        let reason = pane.remoteLocation != nil ? "仅支持本机目录" :
            roots.count > 1 ? "请选择同一目录中的文件或一个文件夹" : directory == nil ? "请打开实际目录" : nil
        return FileCommand(title: "Git 状态…", icon: "point.3.connected.trianglepath.dotted", key: "gitStatus",
                           reason: reason, detail: directory?.path) {
            if let directory, reason == nil {
                self.developerToolRequest = DeveloperToolRequest(tool: .git(FileReference(directory, follow: true)))
            }
        }
    }

    func checksumCommand() -> FileCommand { checksumCommand(pane: pane, entries: pane.selected) }

    private func checksumCommand(pane: Pane, entries: [FileEntry]) -> FileCommand {
        let reason = pane.remoteLocation != nil ? "仅支持本机文件" : entries.isEmpty ? "请选择文件" :
            entries.contains { $0.isDirectory || $0.isAlias || $0.isLink } ? "请选择普通文件，不含文件夹、替身或链接" : nil
        return FileCommand(title: "计算校验和…", icon: "number", key: "checksum", reason: reason) {
            guard reason == nil else { return }
            self.developerToolRequest = DeveloperToolRequest(tool: .checksum(entries.map { FileReference($0.url) }))
        }
    }

    func externalDiffCommand() -> FileCommand { externalDiffCommand(pane: pane, entries: pane.selected) }

    private func externalDiffCommand(pane: Pane, entries active: [FileEntry]) -> FileCommand {
        let right = pane === tab.right
        let other = tab.split ? (right ? tab.left : tab.right) : nil
        let opposite = other?.selected ?? []
        let here: DiffEndpoint.Source = right ? .right : .left
        var urls: [(URL, DiffEndpoint.Source)] = []
        if active.count == 1, opposite.count == 1 {
            urls = [(active[0].url, here), (opposite[0].url, right ? .left : .right)]
        } else if active.count == 2 { urls = active.map { ($0.url, here) } }
        else if active.isEmpty, let left = tab.left.directory, let right = tab.right?.directory, tab.split,
                tab.left.resourceLibraryID == nil, tab.right?.resourceLibraryID == nil {
            urls = [(left, .left), (right, .right)]
        } else if active.count == 1 { urls = [(active[0].url, here)] }
        let reason = pane.remoteLocation != nil || (other?.remoteLocation != nil && active.count < 2)
            ? "外部比较仅支持本机项目" : active.count > 2 ? "请最多选择两个项目" : nil
        let items = urls.map { DiffEndpoint($0.0, source: $0.1) }
        return FileCommand(title: "使用外部工具比较…", icon: "arrow.left.arrow.right", key: "externalDiff", reason: reason) {
            if reason == nil { self.developerToolRequest = DeveloperToolRequest(tool: .diff(items)) }
        }.validating(items.map(\.file))
    }
}

struct DeveloperToolSheet: View {
    let browser: Browser
    let request: DeveloperToolRequest

    var body: some View {
        switch request.tool {
        case .git(let directory): GitStatusSheet(browser: browser, directory: directory)
        case .checksum(let files): ChecksumSheet(browser: browser, files: files)
        case .diff(let files): ExternalDiffSheet(files: files)
        }
    }
}

private struct GitStatusSheet: View {
    let browser: Browser
    let directory: FileReference
    @Environment(\.dismiss) private var dismiss
    @State private var cancellation = CancellationFlag()
    @State private var generation = 0
    @State private var result: GitWorkingTree?
    @State private var error: String?
    @State private var selection: String?
    @State private var path = ""
    @State private var conflictsOnly = false

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            let entries = result?.filtered(path: path, conflictsOnly: conflictsOnly) ?? []
            let selected = entries.first { $0.id == selection }
            Text("Git 状态").font(.title2)
            HStack {
                TextField("筛选路径或原路径", text: $path).accessibilityLabel("筛选路径或原路径")
                Toggle("只看冲突", isOn: $conflictsOnly)
                if let result { Text("\(entries.count) / \(result.entries.count)").monospacedDigit() }
            }
            Text(directory.location.url.path).font(.caption).textSelection(.enabled)
            if let result {
                LabeledContent("仓库", value: result.repository.path).textSelection(.enabled)
                if let branch = result.branch { LabeledContent("分支", value: branch).textSelection(.enabled) }
                if result.entries.isEmpty {
                    statusMessage("当前目录没有待提交的变更", icon: "checkmark.circle")
                } else if entries.isEmpty {
                    statusMessage("没有匹配的变更", icon: "magnifyingglass")
                } else {
                    Table(entries, selection: $selection) {
                        TableColumn("相对仓库的路径") { entry in
                            let title = entry.previousPath.map { "\($0) → \(entry.path)" } ?? entry.path
                            if entry.isConflict {
                                Label(title, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                                    .lineLimit(1).truncationMode(.middle).help("合并冲突 · " + title)
                            } else {
                                Text(title).lineLimit(1).truncationMode(.middle).help(title)
                            }
                        }
                        TableColumn("暂存区") { entry in Text(entry.stagedDescription) }.width(90)
                        TableColumn("工作树") { entry in Text(entry.isConflict ? "合并冲突" : entry.workingDescription) }.width(90)
                    }
                }
            } else if let error {
                statusMessage("无法读取 Git 状态", icon: "exclamationmark.circle", detail: error)
            } else {
                ProgressView("正在读取工作树…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Button("刷新", action: refresh)
                let target = selected.flatMap { result?.destination(for: $0) }
                Button(target?.parent == true ? "显示最近存在的父目录" : "在文件列表中显示") {
                    guard let selected, let target = result?.destination(for: selected) else { return }
                    dismiss()
                    DispatchQueue.main.async {
                        if target.parent { browser.go(target.url) }
                        else { browser.locate(target.url) }
                    }
                }.disabled(target == nil)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 470)
        .task(id: generation) { await readStatus() }
        .onDisappear { cancellation.cancel() }
    }

    // A plain label avoids an accessibility layout cycle in the macOS 14
    // unavailable-content view when the table is replaced by an empty state.
    private func statusMessage(_ title: String, icon: String, detail: String? = nil) -> some View {
        VStack(spacing: 8) {
            Label(title, systemImage: icon).font(.headline)
            if let detail { Text(detail).textSelection(.enabled).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func refresh() {
        cancellation.cancel()
        cancellation = CancellationFlag()
        error = nil
        result = nil
        selection = nil
        generation += 1
    }

    private func readStatus() async {
        let cancel = cancellation
        let reference = directory
        do {
            let status = try await Task.detached(priority: .userInitiated) {
                try GitWorkingTree.read(reference, cancel: cancel)
            }.value
            if !cancel.isCancelled, !Task.isCancelled { result = status }
        } catch {
            if !cancel.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private struct ChecksumSheet: View {
    let browser: Browser
    @State private var batch: ChecksumBatch
    @Environment(\.dismiss) private var dismiss

    init(browser: Browser, files: [FileReference]) {
        self.browser = browser
        _batch = State(initialValue: ChecksumBatch(files: files))
    }

    var body: some View {
        @Bindable var batch = batch
        VStack(alignment: .leading, spacing: 12) {
            Text("计算校验和").font(.title2)
            HStack {
                Picker("算法", selection: Binding(get: { batch.algorithm }, set: { batch.start($0) })) {
                    ForEach(FileChecksum.allCases) { Text($0.rawValue).tag($0) }
                }.frame(width: 230)
                Text("已处理 \(batch.successes + batch.failures) / \(batch.files.count) · 失败 \(batch.failures) 项")
                Spacer()
                if let i = batch.current {
                    ProgressView().controlSize(.small)
                    Text(batch.files[i].location.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Button("停止") { batch.stop() }
                } else {
                    if batch.stopped { Text("已停止") }
                    if batch.successes < batch.files.count {
                        Button("重试失败和未处理项") { batch.start(batch.algorithm, retry: true) }
                    }
                }
            }
            if batch.files.count == 1 {
                TextField("粘贴期望值（可选）", text: $batch.expected).accessibilityLabel("期望校验和")
                Text(batch.verdict).accessibilityLabel("核对结果，" + batch.verdict)
            }
            List(batch.rows) { row in
                VStack(alignment: .leading, spacing: 5) {
                    Text(row.path).lineLimit(1).truncationMode(.middle).help(row.path)
                    if let hash = row.hash {
                        HStack(alignment: .top) {
                            Text(hash).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            Spacer()
                            Button("复制校验和") {
                                batch.validate(row.id)
                                if batch.rows[row.id].hash == hash { browser.copyText(hash) }
                            }
                        }
                    } else { Text(row.error ?? (batch.current == row.id ? "计算中" : "未处理")).font(.caption).foregroundStyle(.secondary) }
                }
            }
            HStack {
                Text("仅代表计算时的文件版本").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("复制 \(batch.successes) 个结果") {
                    let text = batch.copyResults()
                    if !text.isEmpty { browser.copyText(text) }
                }.disabled(batch.successes == 0)
                Button("关闭") { batch.stop(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 780, height: 430)
        .onAppear { batch.start(batch.algorithm) }
        .onDisappear { batch.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in batch.recheck() }
        .task {
            guard batch.files.count == 1 else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                batch.validate(0)
            }
        }
    }
}

struct ExternalDiffToolPicker: View {
    var systemToolLabel = "FileMerge（opendiff）"
    @Bindable private var library = Library.shared

    var body: some View {
        LabeledContent("外部差异工具") {
            HStack {
                Button(library.settings.externalDiffTool?.path ?? systemToolLabel) {
                    let picker = NSOpenPanel()
                    picker.title = "选择比较工具的可执行文件"
                    picker.prompt = "使用"
                    picker.canChooseDirectories = false
                    picker.directoryURL = library.settings.externalDiffTool?.deletingLastPathComponent()
                    if picker.runModal() == .OK, let url = picker.url {
                        if ExternalDiffTool.isExecutable(url) { library.settings.externalDiffTool = url }
                        else { showError("无法使用该工具", "请选择可执行文件。") }
                    }
                }.lineLimit(1).truncationMode(.middle)
                if library.settings.externalDiffTool != nil {
                    Button("恢复默认") { library.settings.externalDiffTool = nil }
                }
            }
        }
    }
}

private struct ExternalDiffSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var comparison: ExternalComparison
    @State private var invalidInput: DiffInput?
    @State private var validationMessage = ""
    private let library = Library.shared

    init(files: [DiffEndpoint]) {
        let input = DiffInput(base: files.first, compared: files.dropFirst().first, selectedTool: Library.shared.settings.externalDiffTool)
        _comparison = State(initialValue: ExternalComparison(input))
    }

    var body: some View {
        @Bindable var model = comparison
        let input = model.input
        let mode = input.textMode
        let tool = library.settings.externalDiffTool
        let state = input.selectedTool == tool ? model.state : .idle
        VStack(alignment: .leading, spacing: 14) {
            Text("使用外部工具比较").font(.title2)
            item("基准", endpoint: $model.input.base)
            item("对照", endpoint: $model.input.compared)
            Picker("结果", selection: $model.input.textMode) {
                Text("在外部窗口查看").tag(false)
                Text("在此显示命令输出").tag(true)
            }.pickerStyle(.segmented)
            ExternalDiffToolPicker(systemToolLabel: mode ? "系统 diff" : "FileMerge（opendiff）")
            switch state {
            case .finished(let output):
                ScrollView([.vertical, .horizontal]) {
                    Text(output).font(.system(.caption, design: .monospaced))
                        .fixedSize(horizontal: true, vertical: false).textSelection(.enabled)
                }.frame(height: 310)
            case .failed(let message): Text(message).foregroundStyle(.red).textSelection(.enabled)
            case .stopped: Text("已停止").foregroundStyle(.secondary)
            case .idle: EmptyView()
            case .running: ProgressView(mode ? "正在比较…" : "正在启动…").controlSize(.small)
            }
            if invalidInput == input && state == .idle {
                Text(validationMessage).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Button("交换两项") {
                    var next = model.input
                    (next.base, next.compared) = (next.compared, next.base)
                    model.input = next
                }.disabled(input.base == nil && input.compared == nil)
                Spacer()
                if state == .running && mode { Button("停止") { model.invalidate(stopped: true) } }
                Button("关闭") { model.invalidate(); dismiss() }.keyboardShortcut(.cancelAction)
                Button(mode ? "比较" : "打开比较") {
                    model.start(isCurrent: { library.settings.externalDiffTool == tool }, opened: { dismiss() })
                }.keyboardShortcut(.defaultAction)
                    .disabled(state == .running || invalidInput == input || input.base == nil || input.compared == nil || input.selectedTool != tool)
            }
        }
        .padding(20).frame(width: 650)
        .onChange(of: tool, initial: true) { _, value in model.input.selectedTool = value }
        .task(id: input) {
            invalidInput = nil
            guard input.base != nil && input.compared != nil else { return }
            do {
                _ = try await Task.detached { try input.paths() }.value
            } catch {
                guard !Task.isCancelled, model.input == input else { return }
                validationMessage = error.localizedDescription
                invalidInput = input
            }
        }
        .onDisappear { model.invalidate() }
    }

    private func item(_ label: String, endpoint: Binding<DiffEndpoint?>) -> some View {
        let entry = endpoint.wrappedValue
        return LabeledContent(label + (entry.map { " · " + $0.source.rawValue } ?? "")) {
            Button(entry?.file.location.url.path ?? "选择文件或文件夹…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = true
                panel.directoryURL = entry?.file.location.url.deletingLastPathComponent()
                if panel.runModal() == .OK, let url = panel.url { endpoint.wrappedValue = DiffEndpoint(url, source: .manual) }
            }.lineLimit(1).truncationMode(.middle)
        }
    }
}

enum ExternalDiffTool {
    static func isExecutable(_ url: URL) -> Bool {
        let resolved = url.resolvingSymlinksInPath()
        return (try? resolved.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            && FileManager.default.isExecutableFile(atPath: resolved.path)
    }

    static func text(_ executable: URL, compared: [URL], systemDiff: Bool, cancel: CancellationFlag) throws -> String {
        guard isExecutable(executable) else { throw FileProblem("比较工具不可用，请选择已安装的可执行文件。") }
        let arguments = (systemDiff ? ["-ru", "--"] : []) + compared.map(\.path)
        let result = try CommandExecution.run(executable, arguments: arguments, environment: ProcessInfo.processInfo.environment,
                                              timeout: 60, cancel: cancel)
        let diagnostics = String(decoding: result.error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.code == 0 || result.code == 1 && (systemDiff || !result.output.isEmpty) else {
            throw FileProblem(diagnostics.isEmpty ? "比较工具退出状态 \(result.code)。" : diagnostics)
        }
        let output = String(decoding: result.output, as: UTF8.self)
        if !diagnostics.isEmpty { return output + (output.isEmpty ? "" : "\n") + diagnostics }
        if !output.isEmpty { return output }
        if systemDiff { return result.code == 0 ? "两项一致，未发现差异。" : "两项存在差异。" }
        return "工具未输出差异信息，无法判断两项是否一致。"
    }

    static func launch(_ executable: URL, compared: [URL]) throws {
        guard isExecutable(executable) else {
            throw FileProblem("比较工具不可用，请在设置中选择已安装的可执行文件。")
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = compared.map(\.path)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SugarBarn-diff-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            let diagnostics = try FileOperations.create(in: directory, name: "diagnostics", isDirectory: false)
            let file = try FileHandle(forWritingTo: diagnostics)
            defer { try? file.close() }
            process.standardError = file
            process.terminationHandler = { task in
                defer { try? FileManager.default.removeItem(at: directory) }
                guard task.terminationStatus != 0 else { return }
                let diagnostic = (try? String(contentsOf: diagnostics, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let reason = diagnostic.flatMap { $0.isEmpty ? nil : $0 } ?? "比较工具退出状态 \(task.terminationStatus)。"
                Task { @MainActor in showError("外部比较工具未能完成", compared.map(\.lastPathComponent).joined(separator: " ↔ ") + "\n" + reason) }
            }
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}
