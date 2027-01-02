import AppKit
import SwiftUI

struct ShortcutPreferences: View {
    private struct Recording: Identifiable {
        let id = UUID()
        var actionID: String?
        var draft: ShortcutBinding?
    }
    private struct ReturnPoint {
        let recording: Recording
        let query: String
        let modified: Bool
    }

    @Bindable private var library = Library.shared
    @State private var query = ""
    @State private var modified = false
    @State private var recording: Recording?
    @State private var stack: [ReturnPoint] = []
    @State private var focusID: String?
    @State private var confirmingReset = false
    @State private var settingsError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("命令、组名或按键（如 Cmd+Z、Esc）", text: $query)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("查找快捷键")
                Button("按键查找") { recording = Recording() }
                Toggle("只看已修改", isOn: $modified)
                Picker("键位", selection: Binding(get: { library.settings.keys }, set: preview)) {
                    ForEach(KeyPreset.allCases) { Text($0.rawValue).tag($0) }
                }.fixedSize()
                Button("恢复全部默认…") { confirmingReset = true }
                    .disabled(library.settings.shortcuts?.isEmpty != false)
            }.padding(14)
            if let point = stack.last {
                Button("返回录制 " + (point.recording.draft?.label ?? "")) {
                    stack.removeLast()
                    modified = point.modified
                    query = point.query
                    focusID = point.recording.actionID
                    recording = point.recording
                }.padding(.bottom, 8)
            }
            Divider()
            let actions = library.shortcutActions.filter { library.settings.matches($0, query: query, modified: modified) }
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(Set(actions.map(\.group))).sorted(), id: \.self) { group in
                        Section(group) {
                            ForEach(actions.filter { $0.group == group }) { action in
                                shortcutRow(action).id(action.id)
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .overlay { if actions.isEmpty { ContentUnavailableView.search(text: query) } }
                .onChange(of: focusID) { _, id in
                    if let id { DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) } }
                }
            }
            Text("文件区含远程列表，实际可用性取决于选区和权限。文本编辑和终端输入优先。")
                .font(.caption).foregroundStyle(.secondary).padding(8)
        }
        .sheet(item: $recording) { item in
            ShortcutRecorder(actionID: item.actionID, initial: item.draft) { key, owner in
                if let owner {
                    stack.append(.init(recording: Recording(actionID: item.actionID, draft: key), query: query, modified: modified))
                    query = ""
                    focusID = owner
                } else { query = key.label }
                modified = false
                recording = nil
            }
            .onAppear { ClipboardHotKey.shared.setRecordingShortcut(true) }
            .onDisappear { ClipboardHotKey.shared.setRecordingShortcut(false) }
        }
        .confirmationDialog("恢复所有快捷键？", isPresented: $confirmingReset) {
            Button("恢复默认", role: .destructive) { update { $0.shortcuts = nil } }
            Button("取消", role: .cancel) {}
        }
        .alert("快捷键冲突", isPresented: Binding(get: { settingsError != nil }, set: { if !$0 { settingsError = nil } })) {
            Button("好", role: .cancel) { settingsError = nil }
        } message: { Text(settingsError ?? "") }
    }

    private func shortcutRow(_ action: ShortcutAction) -> some View {
        let bindings = library.settings.effectiveShortcuts(action, global: ClipboardHotKey.shared.isGlobal)
        return HStack {
            Text(action.title).fontWeight(focusID == action.id ? .bold : .regular)
            Spacer()
            ForEach(bindings) { item in
                VStack(alignment: .trailing) {
                    Text(item.binding.label).monospaced()
                    Text(item.source + " · " + item.scope).font(.caption).foregroundStyle(.secondary)
                }
            }
            Button(bindings.isEmpty ? (library.settings.shortcuts?[action.id] == nil ? "录制…" : "已清除") : "修改…") {
                recording = Recording(actionID: action.id)
            }.accessibilityLabel("设置 \(action.title) 快捷键")
        }
        .contextMenu {
            Button("录制快捷键…", systemImage: "keyboard") { recording = Recording(actionID: action.id) }
            Button("清除快捷键", systemImage: "xmark.circle") {
                update { $0.shortcuts = ($0.shortcuts ?? [:]).merging([action.id: .unassigned]) { _, new in new } }
            }.disabled(bindings.isEmpty)
            Button("恢复默认", systemImage: "arrow.uturn.backward") { update { $0.shortcuts?[action.id] = nil } }
                .disabled(library.settings.shortcuts?[action.id] == nil)
        }
    }

    private func preview(_ preset: KeyPreset) {
        let old = library.settings
        guard old.keys != preset else { return }
        var copy = old
        copy.keys = preset
        let issues = library.newShortcutConflicts(copy)
        let lines = library.shortcutActions.compactMap { action -> String? in
            let before = old.shortcutBindings(for: action.id), after = copy.shortcutBindings(for: action.id)
            guard before != after else { return nil }
            return action.title + "  " + before.map(\.label).joined(separator: " / ") + " → " + after.map(\.label).joined(separator: " / ")
        }
        let alert = NSAlert()
        alert.messageText = issues.isEmpty ? "切换到 \(preset.rawValue) 键位？" : "快捷键冲突，已保留原键位"
        alert.informativeText = (issues + lines).joined(separator: "\n")
        alert.addButton(withTitle: issues.isEmpty ? "取消" : "好")
        if issues.isEmpty { alert.addButton(withTitle: "切换") }
        if alert.runModal() == .alertSecondButtonReturn { update { $0.keys = preset } }
    }

    private func update(_ change: (inout Preferences) -> Void) {
        do { try library.updateShortcuts(change) }
        catch { settingsError = error.localizedDescription }
    }
}

private struct ShortcutRecorder: View {
    let actionID: String?
    let choose: (ShortcutBinding, String?) -> Void
    @Bindable private var library = Library.shared
    @Environment(\.dismiss) private var dismiss
    @State private var binding: ShortcutBinding?
    @State private var message: String?

    init(actionID: String?, initial: ShortcutBinding?, choose: @escaping (ShortcutBinding, String?) -> Void) {
        self.actionID = actionID
        self.choose = choose
        _binding = State(initialValue: initial)
    }

    var body: some View {
        let action = library.shortcutActions.first { $0.id == actionID }
        let owners = binding.map { library.shortcutActions(for: $0, using: library.settings).filter { $0.id != actionID } } ?? []
        VStack(alignment: .leading, spacing: 16) {
            Text(action?.title ?? (actionID == nil ? "按键查找" : "原命令已移除")).font(.title3.weight(.semibold))
            Text(binding?.label ?? "按下快捷键组合，Esc 取消")
                .font(.system(.title2, design: .monospaced))
                .frame(maxWidth: .infinity, minHeight: 55)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("录制的快捷键")
            if let message { Text(message).foregroundStyle(.secondary) }
            if let binding, !owners.isEmpty {
                ScrollView {
                    ForEach(owners) { owner in
                        HStack {
                            let keys = library.settings.effectiveShortcuts(owner, global: ClipboardHotKey.shared.isGlobal)
                            Text(owner.title + " · " + (keys.first { $0.binding == binding }?.scope ?? owner.group))
                            Spacer()
                            Button("定位占用项") { choose(binding, owner.id) }
                        }
                    }
                }.frame(height: min(140, CGFloat(owners.count * 36)))
            }
            HStack {
                if action != nil {
                    Button("清除") { save(.unassigned) }
                    Button("恢复默认") { save(nil) }
                }
                Spacer()
                Button("取消") { dismiss() }
                if action != nil {
                    Button("保存") { if let binding { save(binding) } }
                        .buttonStyle(AppButtonStyle.prominent)
                        .disabled(binding == nil || !owners.isEmpty || message != nil)
                }
            }
        }
        .padding(20).frame(width: 460)
        .background {
            ShortcutRecorderInput { key in
                if key.key == "escape", key.modifiers == 0 { dismiss(); return }
                if actionID == nil && key.isAssignable { choose(key, nil); return }
                binding = key
                message = key.isAssignable ? nil : "字母、数字及标点请搭配修饰键使用。"
            }
        }
    }

    private func save(_ binding: ShortcutBinding?) {
        guard let actionID, library.shortcutActions.contains(where: { $0.id == actionID }) else { return }
        do {
            try library.updateShortcuts {
                var shortcuts = $0.shortcuts ?? [:]
                shortcuts[actionID] = binding
                $0.shortcuts = shortcuts.isEmpty ? nil : shortcuts
            }
            dismiss()
        } catch { message = error.localizedDescription }
    }
}

private struct ShortcutRecorderInput: NSViewRepresentable {
    let record: (ShortcutBinding) -> Void

    func makeNSView(context: Context) -> InputView { InputView() }
    func updateNSView(_ view: InputView, context: Context) { view.record = record }

    final class InputView: NSView {
        var record: ((ShortcutBinding) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if window != nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self, let window, event.window === window, window.isKeyWindow,
                          let record, let key = ShortcutBinding(event: event) else { return event }
                    if !event.isARepeat { record(key) }
                    return nil
                }
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
