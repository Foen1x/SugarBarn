import FileCore
import SwiftUI

struct SaveRemoteActionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var selected: Set<UUID> = []
    @State private var error: String?

    private var available: [RemoteFileTask] { RemoteTransfers.shared.items.filter(\.verifiedForReuse) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("保存可复用远程动作").font(.title2)
            TextField("动作名称", text: $name)
            List(available) { task in
                Toggle(isOn: Binding(get: { selected.contains(task.id) }, set: {
                    if $0 { selected.insert(task.id) } else { selected.remove(task.id) }
                })) {
                    RemoteActionPaths(step: RemoteActionStep(task))
                }
                .toggleStyle(.checkbox)
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存动作", action: save).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selected.isEmpty)
            }
        }
        .padding(18).frame(width: 650, height: 420)
    }

    private func save() {
        do {
            let action = try RemoteAction(name: name, completed: available.filter { selected.contains($0.id) })
            try Library.shared.saveRemoteAction(action)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct RunRemoteActionSheet: View {
    let browser: Browser
    let action: RemoteAction
    @Environment(\.dismiss) private var dismiss
    @State private var confirmMoves = false
    @State private var error: String?
    @State private var prepared: [RemoteFileTask]?

    private var moves: Bool { action.steps.contains { $0.kind == .move } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(action.name).font(.title2)
            List(Array(action.steps.enumerated()), id: \.element.id) { index, step in
                VStack(alignment: .leading, spacing: 3) {
                    RemoteActionPaths(step: step)
                    if let issue = prepared?[index].reason {
                        Text(issue).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if prepared == nil { ProgressView("正在核对来源…") }
            Text("同名冲突在执行时处理。").font(.caption).foregroundStyle(.secondary)
            if moves {
                Toggle("目标写入并通过校验后，移除已完成移动项的来源", isOn: $confirmMoves)
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("加入任务队列", action: run).keyboardShortcut(.defaultAction)
                    .disabled(prepared?.count != action.steps.count || (moves && !confirmMoves))
            }
        }
        .padding(18).frame(width: 650, height: 420)
        .task {
            let snapshot = await RemoteTransfers.shared.prepareAction(action)
            if !Task.isCancelled { prepared = snapshot }
        }
    }

    private func run() {
        do {
            guard let prepared else { return }
            try RemoteTransfers.shared.addAction(action, prepared: prepared)
            browser.remoteActionQueued = true
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct RemoteActionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable private var library = Library.shared
    @State private var editing: RemoteAction?
    @State private var removing: RemoteAction?
    @State private var name = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("管理远程动作").font(.title2)
            if library.remoteActions.isEmpty {
                Text("完成并核验远程传输后，可从任务中心选择「保存为可复用动作」。")
                    .foregroundStyle(.secondary)
            }
            List(library.remoteActions) { action in
                HStack {
                    VStack(alignment: .leading) {
                        Text(action.name)
                        Text("\(action.steps.count) 个步骤").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("重命名") {
                        editing = action
                        name = action.name
                        error = nil
                    }
                    Button("移除", role: .destructive) { removing = action }
                }.buttonStyle(AppButtonStyle.borderless)
            }
            if let editing {
                HStack {
                    TextField("动作名称", text: $name)
                    Button("取消重命名") { self.editing = nil; error = nil }
                    Button("保存名称") { rename(editing) }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18).frame(width: 520, height: 360)
        .confirmationDialog("移除这个远程动作？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            if let removing {
                Button("移除动作", role: .destructive) {
                    library.remoteActions.removeAll { $0.id == removing.id }
                    if editing?.id == removing.id { editing = nil }
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func rename(_ action: RemoteAction) {
        do {
            guard library.remoteActions.contains(action) else {
                editing = nil
                throw FileProblem("此动作已更新或移除。")
            }
            var renamed = action
            renamed.name = name
            try library.saveRemoteAction(renamed)
            editing = nil
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

private struct RemoteActionPaths: View {
    let step: RemoteActionStep

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(step.operation).font(.headline)
            LabeledContent("来源", value: step.source)
            LabeledContent("预定目标", value: step.destination)
            if let verified = step.verifiedDestination {
                LabeledContent("上次实际目标", value: verified)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .padding(.vertical, 4)
    }
}
