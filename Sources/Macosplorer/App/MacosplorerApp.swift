import AppKit
import FileCore
import SwiftUI

@main
struct MacosplorerApp: App {
    var body: some Scene {
        WindowGroup("Macosplorer", id: "browser", for: UUID.self) { $movedTab in
            Workspace(movedTab: movedTab)
        }
            .defaultSize(width: 1140, height: 720)
            .commands { BrowserMenus() }
        Settings { PreferencesView() }
    }
}

struct BrowserFocusKey: FocusedValueKey { typealias Value = Browser }
extension FocusedValues {
    var browser: Browser? {
        get { self[BrowserFocusKey.self] }
        set { self[BrowserFocusKey.self] = newValue }
    }
}

extension Browser {
    private static var pendingWindowTabs: [UUID: (tab: BrowserTab, source: Browser)] = [:]

    func duplicateTab(_ source: BrowserTab) {
        let tab = restoredTab(snapshot(source))
        tabs.append(tab)
        activateTab(tab)
    }

    func moveTab(_ tab: BrowserTab, open: OpenWindowAction) {
        guard Self.pendingWindowTabs[tab.id] == nil else { return }
        Self.pendingWindowTabs[tab.id] = (tab, self)
        open(id: "browser", value: tab.id)
    }

    func acceptMovedTab(_ id: UUID?) {
        guard let id, let pending = Self.pendingWindowTabs.removeValue(forKey: id),
              pending.source.tabs.contains(where: { $0.id == id }) else { return }
        pending.source.closeTab(pending.tab)
        tabs = [pending.tab]
        activateTab(pending.tab)
    }

    func snapshot(_ tab: BrowserTab) -> TabSnapshot {
        TabSnapshot(left: tab.left.location, right: tab.right?.location, split: tab.split, onRight: tab.onRight)
    }

    func restoredTab(_ snapshot: TabSnapshot) -> BrowserTab {
        let tab = BrowserTab(snapshot.left, hidden: settings.hidden)
        if snapshot.split {
            tab.split = true
            tab.onRight = snapshot.onRight
            tab.right = Pane(location: snapshot.right, showHidden: settings.hidden)
        }
        return tab
    }
}

struct BrowserMenus: Commands {
    @FocusedValue(\.browser) private var browser
    private let library = Library.shared
    private let operations = OperationCenter.shared

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("新建标签") { browser?.newTab() }.keyboardShortcut("t").disabled(browser == nil)
            Button("关闭标签") { if let browser { browser.closeTab(browser.tab) } }
                .keyboardShortcut("w", modifiers: [.command, .shift]).disabled(browser == nil)
        }
        CommandGroup(after: .undoRedo) {
            Button(operations.undoAction?.title ?? "撤销文件操作") { operations.undo() }
                .keyboardShortcut("z", modifiers: [.command, .option])
                .disabled(operations.undoAction == nil || operations.running || operations.undoing)
        }
        CommandMenu("文件操作") {
            if let browser {
                let pane = browser.pane
                let entries = pane.selected
                Button("打开    \(library.settings.keys.openHint)") { browser.open(entries) }.disabled(entries.isEmpty)
                button(browser.previewCommand(entries))
                button(browser.renameCommand(entries, pane: pane))
                Divider()
                button(browser.createCommand(pane.directory, folder: true)).keyboardShortcut("n", modifiers: [.command, .shift])
                button(browser.createCommand(pane.directory, folder: false))
                Divider()
                button(browser.copyCommand(entries))
                button(browser.copyCommand(entries, cut: true))
                button(browser.pasteCommand(pane.directory))
                button(browser.stackCommand(entries))
                Divider()
                button(browser.transferCommand(.copy, pane: pane, entries: entries)).keyboardShortcut("c", modifiers: [.command, .option])
                button(browser.transferCommand(.move, pane: pane, entries: entries)).keyboardShortcut("m", modifiers: [.command, .option])
                Divider()
                button(browser.trashCommand(entries))
            }
        }
        CommandMenu("视图") {
            if let browser {
                let pane = browser.pane
                Button("详情列表") { pane.viewMode = .details; browser.focusOrReport(.files) }.keyboardShortcut("1")
                Button("图标视图") { pane.viewMode = .icons; browser.focusOrReport(.files) }.keyboardShortcut("2")
                Divider()
                Toggle("显示隐藏项", isOn: Binding(get: { library.settings.hidden }, set: { library.settings.hidden = $0 }))
                    .keyboardShortcut(".", modifiers: [.command, .shift])
                Toggle("显示扩展名", isOn: Binding(get: { library.settings.extensions }, set: { library.settings.extensions = $0 }))
                Toggle("项目复选框", isOn: Binding(get: { library.settings.checkboxes }, set: { library.settings.checkboxes = $0 }))
                Divider()
                Button(browser.tab.split ? "关闭双窗格" : "打开双窗格") { browser.toggleSplit() }.keyboardShortcut("d", modifiers: [.command, .shift])
                Button("切换活动窗格") { browser.switchPane() }.keyboardShortcut(.tab, modifiers: [.option]).disabled(!browser.tab.split)
                Button("显示暂存区") { browser.toggleStack() }
                let shortcut = library.settings.terminalShortcut
                button(browser.terminalCommand(pane.directory, targeted: false))
                    .keyboardShortcut(KeyEquivalent(shortcut.key.first ?? "t"), modifiers: shortcut.swiftUIFlags)
                Button("任务中心") { browser.showingTasks = true }
            }
        }
        CommandMenu("前往") {
            if let browser {
                Button("主页") { browser.navigate(nil) }
                Button("后退") { if let index = browser.pane.historyBack.first?.0 { browser.goHistory(index) } }
                    .keyboardShortcut("[").disabled(!browser.pane.canBack)
                Button("前进") { if let index = browser.pane.historyForward.first?.0 { browser.goHistory(index) } }
                    .keyboardShortcut("]").disabled(!browser.pane.canForward)
                Button("向上") { browser.goUp() }.disabled(browser.pane.directory?.path == nil || browser.pane.directory?.path == "/")
                Button("编辑地址    \(library.settings.keys.addressHint)") { browser.focus(.address) }
                Button("搜索当前目录") { browser.focus(.search) }.keyboardShortcut("f").disabled(browser.pane.directory == nil)
                Button("聚焦侧栏") { browser.focus(.sidebar) }.keyboardShortcut("l", modifiers: [.control, .option])
                Button("聚焦文件列表") { browser.focusOrReport(.files) }.keyboardShortcut("l", modifiers: [.command, .option])
                Button("上一个标签") { browser.cycleTab(-1) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
                Button("下一个标签") { browser.cycleTab(1) }.keyboardShortcut(.tab, modifiers: [.control])
            }
        }
    }

    private func button(_ command: FileCommand) -> some View {
        Button(command.title + (command.hint.isEmpty ? "" : "    \(command.hint)"), action: command.perform)
            .disabled(!command.enabled)
    }
}

extension TerminalShortcut {
    var swiftUIFlags: EventModifiers {
        switch self {
        case .grave: .control
        case .t: [.control, .option]
        case .j: [.command, .shift]
        }
    }
}

struct PreferencesView: View {
    @Bindable private var library = Library.shared

    var body: some View {
        Form {
            Picker("启动位置", selection: $library.settings.startup) {
                ForEach(Startup.allCases) { Text($0.rawValue).tag($0) }
            }
            if library.settings.startup == .folder {
                LabeledContent("指定目录") {
                    Button(library.settings.startupFolder?.url.path ?? "个人目录 · 选择…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.directoryURL = library.settings.startupFolder?.url ?? FileManager.default.homeDirectoryForCurrentUser
                        if panel.runModal() == .OK, let url = panel.url { library.settings.startupFolder = LocationReference(url) }
                    }
                }
            }
            Picker("文件列表键位", selection: $library.settings.keys) {
                ForEach(KeyPreset.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("显示终端快捷键", selection: $library.settings.terminalShortcut) {
                ForEach(TerminalShortcut.allCases) { Text($0.rawValue).tag($0) }
            }
            Toggle("显示隐藏项", isOn: $library.settings.hidden)
            Toggle("显示扩展名", isOn: $library.settings.extensions)
            Toggle("项目复选框", isOn: $library.settings.checkboxes)
        }
        .formStyle(.grouped).frame(width: 485, height: 310)
    }
}
