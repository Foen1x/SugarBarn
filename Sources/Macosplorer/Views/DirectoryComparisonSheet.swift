import FileCore
import SwiftUI

struct ComparisonRequest: Identifiable {
    let id = UUID()
    let left: FileReference
    let right: FileReference
}

extension Browser {
    func compareCommand() -> FileCommand {
        let left = tab.left.directory
        let right = tab.split ? tab.right?.directory : nil
        let reason: String?
        if !tab.split { reason = "需要双窗格" }
        else if left == nil || right == nil { reason = "需要两个可访问的目录" }
        else if left?.path == right?.path { reason = "两侧为同一目录" }
        else { reason = nil }
        return FileCommand(title: "比较两侧目录…", icon: "rectangle.split.2x1", reason: reason) {
            guard let left, let right else { return }
            self.comparisonRequest = ComparisonRequest(left: FileReference(left, follow: true),
                                                       right: FileReference(right, follow: true))
        }
    }
}

struct DirectoryComparisonSheet: View {
    let browser: Browser
    let request: ComparisonRequest
    @Environment(\.dismiss) private var dismiss
    @State private var verify = false
    @State private var toRight = true
    @State private var flag = CancellationFlag()
    @State private var generation = 0
    @State private var comparison: DirectoryComparison?
    @State private var checked: Set<String> = []
    @State private var error: String?

    private var destination: FileReference { toRight ? request.right : request.left }
    private var writable: Bool { destination.location.availableURL.map(browser.canWrite) == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("比较两侧目录").font(.title2)
            LabeledContent("左侧", value: request.left.location.url.path).textSelection(.enabled)
            LabeledContent("右侧", value: request.right.location.url.path).textSelection(.enabled)
            HStack {
                Toggle("校验文件内容", isOn: $verify).help("逐文件读取，检查大小与时间相同的文件。")
                Spacer()
                Button("重新比较", action: restart)
            }
            .onChange(of: verify) { _, _ in restart() }
            if let comparison {
                results(comparison)
            } else if let error {
                Text(error).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
            } else {
                ProgressView("正在比较目录…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("执行 \(checked.count) 项单向更新") {
                    guard let comparison, writable else { return }
                    browser.operations.enqueue(comparison.updatePlan(selected: checked, toRight: toRight))
                    dismiss()
                }
                .disabled(checked.isEmpty || comparison == nil || !writable)
            }
        }
        .padding(20)
        .frame(width: 795, height: 540)
        .task(id: generation) { await runComparison() }
        .onDisappear { flag.cancel() }
    }

    @ViewBuilder
    private func results(_ comparison: DirectoryComparison) -> some View {
        HStack {
            Picker("单向更新方向", selection: $toRight) {
                Text("左侧 → 右侧").tag(true)
                Text("右侧 → 左侧").tag(false)
            }
            .pickerStyle(.segmented)
            .onChange(of: toRight) { _, _ in checked.removeAll() }
            Spacer()
            Button("勾选可更新项") {
                checked = Set(comparison.differences.filter { comparison.updateIssue($0, toRight: toRight) == nil }.map(\.path))
            }.disabled(!writable)
            Button("清空勾选") { checked.removeAll() }.disabled(checked.isEmpty)
        }
        Text(writable ? "更新将替换勾选的同名文件，并为勾选的新增项建立缺失的上级目录。目标独有项目会保留。"
                      : "目标目录只读或不可用。")
            .font(.caption).foregroundStyle(.secondary)
        if comparison.differences.isEmpty {
            ContentUnavailableView("两侧没有差异", systemImage: "checkmark.circle")
        } else {
            Table(comparison.differences) {
                TableColumn("选择") { row in
                    Toggle("更新 \(row.path)", isOn: selection(row))
                        .labelsHidden()
                        .disabled(!writable || comparison.updateIssue(row, toRight: toRight) != nil)
                }.width(45)
                TableColumn("相对路径") { row in Text(row.path).help(row.path) }
                TableColumn("差异") { row in Text(row.kind.rawValue) }.width(min: 90, ideal: 95)
                TableColumn("动作") { row in
                    Text(comparison.updateIssue(row, toRight: toRight) ?? action(row))
                        .foregroundStyle(.secondary)
                }.width(min: 145, ideal: 190)
            }
        }
    }

    private func action(_ row: DirectoryDifference) -> String {
        let source = toRight ? row.left : row.right
        let target = toRight ? row.right : row.left
        if target == nil { return source?.isFolder == true ? "新增目录" : "新增" }
        return source?.isFolder == true ? "更新目录权限" : "替换"
    }

    private func selection(_ row: DirectoryDifference) -> Binding<Bool> {
        Binding(get: { checked.contains(row.path) }, set: { selected in
            if selected { checked.insert(row.path) } else { checked.remove(row.path) }
        })
    }

    private func restart() {
        flag.cancel()
        flag = CancellationFlag()
        checked.removeAll()
        comparison = nil
        error = nil
        generation += 1
    }

    private func runComparison() async {
        let flag = flag
        let verify = verify
        let request = request
        let work = Task.detached(priority: .userInitiated) {
            try DirectoryComparison.compare(left: request.left, right: request.right, verifyContents: verify, cancel: flag)
        }
        do {
            let result = try await work.value
            try Task.checkCancellation()
            guard !flag.isCancelled else { return }
            comparison = result
        } catch is CancellationError {
        } catch {
            if !flag.isCancelled { self.error = error.localizedDescription }
        }
    }
}
