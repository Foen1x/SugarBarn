import SwiftUI

/// The settings scene can close without going through a SwiftUI button.
/// Forward all unrelated delegate messages to the window's original delegate.
struct EditorCloseGuard: NSViewRepresentable {
    var shouldClose: () -> Bool

    func makeNSView(context: Context) -> Bridge { Bridge() }
    func updateNSView(_ view: Bridge, context: Context) { view.check = shouldClose }
    static func dismantleNSView(_ view: Bridge, coordinator: ()) { view.detach() }

    final class Bridge: NSView, NSWindowDelegate {
        var check: (() -> Bool)?
        private weak var owner: NSWindow?
        private weak var original: NSWindowDelegate?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            owner = window
            original = window.delegate
            window.delegate = self
            // SwiftUI Settings can hide the panel for Command-W without
            // asking its NSWindowDelegate. Check only events for this window.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let owner, event.window === owner, owner.isKeyWindow,
                      owner.attachedSheet == nil, event.charactersIgnoringModifiers == "w",
                      event.modifierFlags.intersection([.control, .option, .shift, .command]) == .command else { return event }
                return check?() == false ? nil : event
            }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.owner === window, window.delegate !== self else { return }
                self.original = window.delegate
                window.delegate = self
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            if owner?.delegate === self { owner?.delegate = original }
            owner = nil
            original = nil
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || original?.responds(to: selector) == true
        }
        override func forwardingTarget(for selector: Selector!) -> Any? {
            original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard check?() != false else { return false }
            return original?.windowShouldClose?(sender) ?? true
        }
    }
}

struct LayoutScopePicker: View {
    let session: LayoutDraft
    let target: LayoutDraft.Target
    @Binding var local: Bool

    var body: some View {
        HStack {
            if let name = session.workspaceName {
                Picker("范围", selection: $local) {
                    Text("全局").tag(false)
                    Text("本工作区").tag(true)
                }.pickerStyle(.segmented).frame(width: 183)
                Text(name).lineLimit(1).truncationMode(.middle).help(name)
            }
            Text("来源为" + session.source(target)).foregroundStyle(.secondary)
            Spacer()
            if local {
                Button("跟随全局") { session.followGlobal(target) }
            }
            Button("恢复产品默认") { session.reset(target) }
        }
    }
}

struct LayoutFooter: View {
    let session: LayoutDraft
    @Environment(\.dismiss) private var dismiss

    private func mayDiscard() -> Bool {
        guard !session.changes.isEmpty else { return true }
        let prompt = NSAlert()
        prompt.messageText = "有 \(session.changes.count) 处修改尚未保存"
        prompt.informativeText = session.changes.map(\.name).joined(separator: "、")
        prompt.addButton(withTitle: "继续编辑").keyEquivalent = "\r"
        prompt.addButton(withTitle: "放弃更改").hasDestructiveAction = true
        guard prompt.runModal() == .alertSecondButtonReturn else { return false }
        session.discard()
        return true
    }

    var body: some View {
        HStack {
            Text("未保存修改 \(session.changes.count) 处").foregroundStyle(.secondary)
            Spacer()
            Button("取消") { if mayDiscard() { dismiss() } }.keyboardShortcut(.cancelAction)
            Button("保存全部修改") { if session.saveInteractively() { dismiss() } }
                .keyboardShortcut(.defaultAction).disabled(session.changes.isEmpty)
        }
        .background(EditorCloseGuard(shouldClose: mayDiscard))
    }
}
