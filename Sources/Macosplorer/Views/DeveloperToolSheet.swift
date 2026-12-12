import AppKit
import FileCore
import SwiftUI

struct DeveloperToolRequest: Identifiable {
    enum Tool {
        case git(FileReference)
        case checksum([FileReference])
        case diff([FileReference])
    }

    let id = UUID()
    let tool: Tool
}

extension Browser {
    func gitStatusCommand() -> FileCommand {
        let directory = pane.resourceLibraryID == nil ? pane.directory : nil
        return FileCommand(title: "Git 状态…", icon: "point.3.connected.trianglepath.dotted", reason: directory == nil ? "请打开实际目录" : nil) {
            if let directory {
                self.developerToolRequest = DeveloperToolRequest(tool: .git(FileReference(directory, follow: true)))
            }
        }
    }

    func checksumCommand() -> FileCommand {
        let selected = pane.selected
        let reason = selected.isEmpty ? "请选择文件" :
            selected.contains { $0.isDirectory || $0.isAlias || $0.isLink } ? "请选择普通文件" : nil
        return FileCommand(title: "计算校验和…", icon: "number", reason: reason) {
            self.developerToolRequest = DeveloperToolRequest(tool: .checksum(selected.map { FileReference($0.url) }))
        }
    }

    func externalDiffCommand() -> FileCommand {
        let active = pane.selected
        let opposite = other?.selected ?? []
        let urls: [URL]
        if active.count == 1, opposite.count == 1 { urls = [active[0].url, opposite[0].url] }
        else if active.count == 2 { urls = active.map(\.url) }
        else if active.isEmpty, let left = tab.left.directory, let right = tab.right?.directory, tab.split,
                tab.left.resourceLibraryID == nil, tab.right?.resourceLibraryID == nil {
            urls = [left, right]
        } else { urls = active.count == 1 ? [active[0].url] : [] }
        return FileCommand(title: "使用外部工具比较…", icon: "arrow.left.arrow.right") {
            self.developerToolRequest = DeveloperToolRequest(tool: .diff(urls.map { FileReference($0, follow: true) }))
        }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("Git 状态").font(.title2)
            Text(directory.location.url.path).font(.caption).textSelection(.enabled)
            if let result {
                LabeledContent("仓库", value: result.repository.path).textSelection(.enabled)
                if let branch = result.branch { LabeledContent("分支", value: branch).textSelection(.enabled) }
                if result.entries.isEmpty {
                    ContentUnavailableView("当前目录没有待提交的变更", systemImage: "checkmark.circle")
                } else {
                    Table(result.entries, selection: $selection) {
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
                ContentUnavailableView("无法读取 Git 状态", systemImage: "exclamationmark.circle", description: Text(error))
            } else {
                ProgressView("正在读取工作树…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Button("刷新", action: refresh)
                if let entry = result?.entries.first(where: { $0.id == selection }), let result {
                    Button("在文件列表中显示") {
                        let item = result.repository.appendingPathComponent(entry.path)
                        dismiss()
                        DispatchQueue.main.async {
                            if (try? FileIdentity(item)) != nil { browser.locate(item) }
                            else { browser.go(item.deletingLastPathComponent()) }
                        }
                    }
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 720, height: 470)
        .task(id: generation) { await readStatus() }
        .onDisappear { cancellation.cancel() }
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
    struct Row: Identifiable {
        let id: Int
        let path: String
        let hash: String?
        let error: String?
    }

    let browser: Browser
    let files: [FileReference]
    @Environment(\.dismiss) private var dismiss
    @State private var algorithm = FileChecksum.sha256
    @State private var cancellation = CancellationFlag()
    @State private var rows: [Row] = []
    @State private var running = true
    @State private var stopped = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("计算校验和").font(.title2)
            HStack {
                Picker("算法", selection: $algorithm) {
                    ForEach(FileChecksum.allCases) { Text($0.rawValue).tag($0) }
                }.frame(width: 230)
                Spacer()
                if running {
                    ProgressView().controlSize(.small)
                    Button("停止") { cancellation.cancel(); running = false; stopped = true }
                }
            }
            if !running {
                Text("\(stopped ? "已停止" : "计算完成") · \(rows.count { $0.hash != nil }) 项完成 · \(rows.count { $0.error != nil }) 项失败 · \(files.count - rows.count) 项未处理")
                    .font(.caption).foregroundStyle(.secondary)
            }
            List(rows) { row in
                VStack(alignment: .leading, spacing: 5) {
                    Text(row.path).lineLimit(1).truncationMode(.middle).help(row.path)
                    if let hash = row.hash {
                        HStack(alignment: .top) {
                            Text(hash).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            Spacer()
                            Button("复制校验和") { browser.copyText(hash) }
                        }
                    } else if let error = row.error { Text(error).font(.caption).foregroundStyle(.secondary) }
                }
            }
            HStack {
                Spacer()
                Button("复制 \(rows.count { $0.hash != nil }) 个结果") {
                    browser.copyText(rows.compactMap { row in
                        row.hash.map { hash in
                            let path = row.path.replacingOccurrences(of: "\\", with: "\\\\")
                                .replacingOccurrences(of: "\n", with: "\\n")
                                .replacingOccurrences(of: "\r", with: "\\r")
                            return (path == row.path ? "" : "\\") + hash + "  " + path
                        }
                    }.joined(separator: "\n"))
                }.disabled(!rows.contains { $0.hash != nil })
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 780, height: 410)
        .task(id: algorithm) { await calculate() }
        .onDisappear { cancellation.cancel() }
    }

    private func calculate() async {
        cancellation.cancel()
        let cancel = CancellationFlag()
        cancellation = cancel
        let algorithm = algorithm
        rows = []
        running = true
        stopped = false
        for (index, file) in files.enumerated() {
            do {
                let hash = try await Task.detached(priority: .userInitiated) {
                    try algorithm.compute(file, cancel: cancel)
                }.value
                guard !cancel.isCancelled, !Task.isCancelled else { return }
                rows.append(.init(id: index, path: file.location.url.path, hash: hash, error: nil))
            } catch {
                guard !cancel.isCancelled, !Task.isCancelled else { return }
                rows.append(.init(id: index, path: file.location.url.path, hash: nil, error: error.localizedDescription))
            }
        }
        running = false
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
    @Bindable private var library = Library.shared
    @State private var left: FileReference?
    @State private var right: FileReference?
    @State private var error: String?
    @State private var launching = false
    @State private var textMode = false
    @State private var output: String?
    @State private var cancellation = CancellationFlag()

    init(files: [FileReference]) {
        _left = State(initialValue: files.first)
        _right = State(initialValue: files.dropFirst().first)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("使用外部工具比较").font(.title2)
            item("基准", reference: $left)
            item("对照", reference: $right)
            Picker("结果", selection: $textMode) {
                Text("在外部窗口查看").tag(false)
                Text("在此显示命令输出").tag(true)
            }.pickerStyle(.segmented)
            ExternalDiffToolPicker(systemToolLabel: textMode ? "系统 diff" : "FileMerge（opendiff）")
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let output {
                ScrollView([.vertical, .horizontal]) {
                    Text(output).font(.system(.caption, design: .monospaced))
                        .fixedSize(horizontal: true, vertical: false).textSelection(.enabled)
                }.frame(height: 310)
            }
            HStack {
                Button("交换两项") { (left, right) = (right, left) }.disabled(left == nil && right == nil)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(launching ? "正在比较…" : textMode ? "比较" : "打开比较", action: launch)
                    .keyboardShortcut(.defaultAction)
                    .disabled(launching || left == nil || right == nil || left?.location.url.path == right?.location.url.path)
            }
        }
        .padding(20).frame(width: 650)
        .onDisappear { cancellation.cancel() }
    }

    private func item(_ label: String, reference: Binding<FileReference?>) -> some View {
        LabeledContent(label) {
            Button(reference.wrappedValue?.location.url.path ?? "选择文件或文件夹…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = true
                panel.directoryURL = reference.wrappedValue?.location.url.deletingLastPathComponent()
                if panel.runModal() == .OK, let url = panel.url { reference.wrappedValue = FileReference(url, follow: true) }
            }.lineLimit(1).truncationMode(.middle)
        }
    }

    private func launch() {
        guard let left, let right else { return }
        launching = true
        error = nil
        output = nil
        let selected = library.settings.externalDiffTool
        let textMode = textMode
        let tool = selected ?? URL(fileURLWithPath: textMode ? "/usr/bin/diff" : "/usr/bin/opendiff")
        let cancel = cancellation
        Task {
            defer { launching = false }
            do {
                let content = try await Task.detached(priority: .userInitiated) { () -> String? in
                    let source = try left.resolve()
                    let target = try right.resolve()
                    let first = try FileIdentity(source, follow: true)
                    let second = try FileIdentity(target, follow: true)
                    guard !first.sameObject(as: second), first.directory == second.directory else {
                        throw FileProblem("请选择两个不同文件，或两个不同文件夹。")
                    }
                    if textMode {
                        return try ExternalDiffTool.text(tool, compared: [source, target], systemDiff: selected == nil, cancel: cancel)
                    }
                    try ExternalDiffTool.launch(tool, compared: [source, target])
                    return nil
                }.value
                if let content { output = content }
                else { dismiss() }
            } catch {
                if !cancel.isCancelled { self.error = error.localizedDescription }
            }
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
        return output.isEmpty ? "比较工具未输出差异。" : output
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
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Macosplorer-diff-\(UUID())", isDirectory: true)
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
                Task { @MainActor in showError("外部比较工具未能完成", reason) }
            }
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}
