import AppKit
import SwiftUI

struct ShortcutPreferences: View {
    @Bindable private var library = Library.shared
    @State private var query = ""
    @State private var recording: ShortcutAction?
    @State private var confirmingReset = false
    @State private var settingsError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TextField("查找命令", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("查找快捷键")
                Picker("文件列表键位", selection: Binding(get: { library.settings.keys }, set: { preset in
                    update { $0.keys = preset }
                })) {
                    ForEach(KeyPreset.allCases) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                Button("恢复全部默认…") { confirmingReset = true }
                    .disabled(library.settings.shortcuts?.isEmpty != false)
            }
            .padding(16)
            Divider()
            let actions = library.shortcutActions.filter {
                query.isEmpty || "\($0.title) \($0.group) \(library.settings.shortcut(for: $0.id).label)"
                    .localizedCaseInsensitiveContains(query)
            }
            List {
                ForEach(Array(Set(actions.map(\.group))).sorted(), id: \.self) { group in
                    Section(group) {
                        ForEach(actions.filter { $0.group == group }) { action in
                            shortcutRow(action)
                        }
                    }
                }
            }
            .listStyle(.inset)
            .overlay {
                if actions.isEmpty { ContentUnavailableView.search(text: query) }
            }
        }
        .sheet(item: $recording) { action in
            ShortcutRecorder(action: action)
                .onAppear { ClipboardHotKey.shared.setRecordingShortcut(true) }
                .onDisappear { ClipboardHotKey.shared.setRecordingShortcut(false) }
        }
        .confirmationDialog("恢复所有快捷键？", isPresented: $confirmingReset) {
            Button("恢复默认", role: .destructive) { library.settings.shortcuts = nil }
            Button("取消", role: .cancel) {}
        }
        .alert("快捷键冲突", isPresented: Binding(get: { settingsError != nil }, set: { if !$0 { settingsError = nil } })) {
            Button("好", role: .cancel) { settingsError = nil }
        } message: { Text(settingsError ?? "") }
    }

    private func shortcutRow(_ action: ShortcutAction) -> some View {
        let label = library.settings.shortcut(for: action.id).label
        return HStack {
            Text(action.title)
            Spacer()
            Button {
                recording = action
            } label: {
                Text(label.isEmpty ? "录制…" : label)
                    .monospaced()
                    .frame(minWidth: 76)
            }
            .accessibilityLabel("设置 \(action.title) 快捷键")
        }
        .contextMenu {
            Button("录制快捷键…", systemImage: "keyboard") { recording = action }
                .labelStyle(.titleAndIcon)
            Button("清除快捷键", systemImage: "xmark.circle") { update { $0.shortcuts = ($0.shortcuts ?? [:]).merging([action.id: .unassigned]) { _, new in new } } }
                .labelStyle(.titleAndIcon)
                .disabled(label.isEmpty)
            Button("恢复默认", systemImage: "arrow.uturn.backward") { update { $0.shortcuts?[action.id] = nil } }
                .labelStyle(.titleAndIcon)
                .disabled(library.settings.shortcuts?[action.id] == nil)
        }
    }

    private func update(_ change: (inout Preferences) -> Void) {
        do { try library.updateShortcuts(change) }
        catch { settingsError = error.localizedDescription }
    }
}

private struct ShortcutRecorder: View {
    let action: ShortcutAction
    @Bindable private var library = Library.shared
    @Environment(\.dismiss) private var dismiss
    @State private var binding: ShortcutBinding?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(action.title).font(.title3.weight(.semibold))
            Text(binding?.label ?? "按下快捷键组合")
                .font(.system(.title2, design: .monospaced))
                .frame(maxWidth: .infinity, minHeight: 55)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("录制的快捷键")
            if let message { Text(message).foregroundStyle(.secondary) }
            HStack {
                Button("清除") { save(.unassigned) }
                Button("恢复默认") { save(nil) }
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") { if let binding { save(binding) } }
                    .buttonStyle(AppButtonStyle.prominent)
                    .disabled(binding == nil || message != nil)
            }
        }
        .padding(20)
        .frame(width: 430)
        .background {
            ShortcutRecorderInput { key in
                if key.key == "escape", key.modifiers == 0 { dismiss(); return }
                binding = key
                if !key.isAssignable {
                    message = "字母、数字及标点请搭配修饰键使用。"
                } else if let conflict = library.shortcutActions(for: key, using: library.settings).first(where: { $0.id != action.id }) {
                    message = "已用于「\(conflict.title)」。"
                } else { message = nil }
            }
        }
    }

    private func save(_ binding: ShortcutBinding?) {
        do {
            try library.updateShortcuts {
                var shortcuts = $0.shortcuts ?? [:]
                shortcuts[action.id] = binding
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
