import FileCore
import SwiftUI

struct BatchRenameRequest: Identifiable {
    let id = UUID()
    let pane: Pane
    let references: [FileReference]
}

struct BatchRenameSheet: View {
    let browser: Browser
    let request: BatchRenameRequest
    @Environment(\.dismiss) private var dismiss
    @State private var rules = RenameRules()
    @State private var shownRules: RenameRules?
    @State private var rows: [RenamePreviewRow] = []
    @State private var applying = false
    @State private var result: BatchRenameResult?

    private var ready: Bool {
        shownRules == rules && rows.contains(where: \.changed) && rows.allSatisfy { $0.issues.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("批量重命名").font(.title2)
            Grid(alignment: .leading, horizontalSpacing: 12) {
                GridRow {
                    TextField("查找", text: $rules.find)
                    TextField("替换为", text: $rules.replacement)
                }
                GridRow {
                    TextField("前缀", text: $rules.prefix)
                    TextField("后缀", text: $rules.suffix)
                }
            }
            .disabled(applying || result != nil)
            HStack {
                Toggle("保留扩展名", isOn: $rules.keepExtension)
                Toggle("连续编号", isOn: $rules.numberItems)
                if rules.numberItems {
                    TextField("起始编号", value: $rules.firstNumber, format: .number).frame(width: 105)
                    Stepper("最少 \(rules.minimumDigits) 位", value: $rules.minimumDigits, in: 1...12)
                }
            }
            .disabled(applying || result != nil)
            if let result {
                Text("已重命名 \(result.undoRecords.count) 项，失败 \(result.failures.count) 项")
                List(Array(result.failures.enumerated()), id: \.offset) { _, message in
                    Text(message).textSelection(.enabled)
                }
            } else {
                Table(rows) {
                    TableColumn("原名称") { row in Text(row.source.lastPathComponent).help(row.source.path) }
                    TableColumn("新名称") { row in Text(row.newName).textSelection(.enabled) }
                    TableColumn("来源目录") { row in
                        let path = row.source.deletingLastPathComponent().path
                        Text(path).truncationMode(.middle).textSelection(.enabled).help(path)
                    }
                    TableColumn("状态") { row in
                        Text(row.issues.isEmpty ? (row.changed ? "可重命名" : "名称未变化") : row.issues.joined(separator: "、"))
                            .foregroundStyle(row.issues.isEmpty ? Color.secondary : Color.red)
                    }
                }
                .opacity(shownRules == rules ? 1 : 0.45)
            }
            HStack {
                if applying || shownRules != rules { ProgressView().controlSize(.small) }
                Spacer()
                Button(result == nil ? "取消" : "关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(applying)
                if result == nil {
                    Button("重命名 \(rows.filter(\.changed).count) 项", action: apply)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!ready || applying)
                }
            }
        }
        .padding(20)
        .frame(width: 790, height: 460)
        .interactiveDismissDisabled(applying)
        .task(id: rules) { await updatePreview() }
    }

    private func updatePreview() async {
        let rules = rules
        let references = request.references
        do {
            try await Task.sleep(for: .milliseconds(150))
            let preview = try await FileWorker.run { BatchRename.preview(references, rules: rules) }
            try Task.checkCancellation()
            rows = preview
            shownRules = rules
        } catch {}
    }

    private func apply() {
        guard ready else { return }
        applying = true
        let rows = rows
        let pane = request.pane
        let origin = pane.currentHistoryLocation
        Task {
            defer { applying = false }
            do {
                let outcome = try await FileWorker.run { BatchRename.apply(rows) }
                if !outcome.undoRecords.isEmpty {
                    browser.operations.undoAction = UndoAction(title: "撤销批量重命名", records: outcome.undoRecords)
                    let movedFolders = outcome.undoRecords.filter(\.identity.directory).map { ($0.original, $0.current) }
                    browser.library.followMovedQuickAccessFolders(movedFolders)
                    if pane.currentHistoryLocation == origin { pane.select(paths: outcome.resultingPaths(for: rows.map(\.source))) }
                    browser.operations.notice = OperationNotice(title: "已重命名 \(outcome.undoRecords.count) 项")
                    var change = DirectoryChange(paths: outcome.undoRecords.flatMap { [$0.original, $0.current] }, immediate: true)
                    for record in outcome.undoRecords { change.renames[record.original] = record.current }
                    DirectoryChanges.shared.submit(change)
                }
                if outcome.failures.isEmpty { dismiss() }
                else { result = outcome }
            } catch { showError("无法批量重命名", error.localizedDescription) }
        }
    }
}
