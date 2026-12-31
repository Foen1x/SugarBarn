import AppKit
import FileCore
import Quartz
import SwiftUI

struct WorkspaceModulePane: View {
    @Environment(\.appTheme) private var theme
    let browser: Browser
    let module: WorkspaceModule

    var body: some View {
        Group {
            switch module {
            case .preview:
                VStack(spacing: 0) {
                    header
                    if let entry = browser.pane.selected.first, !entry.browsable, !entry.isLink {
                        InlineWorkspacePreview(url: entry.url, revision: browser.pane.contentVersion(for: entry))
                    } else {
                        ContentUnavailableView("选择要预览的文件", systemImage: "eye").font(.caption)
                    }
                }
            case .inspector:
                MetadataInspector(browser: browser)
            case .terminal:
                if let session = browser.terminal {
                    TerminalPanel(browser: browser, terminal: session)
                } else {
                    VStack(spacing: 0) {
                        header
                        Spacer()
                        Button("在当前目录启动终端") { browser.showTerminal(new: true) }
                            .disabled(browser.pane.directory == nil && browser.pane.remoteLocation == nil)
                        Spacer()
                    }
                }
            }
        }
        .background(theme.controlColor)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(module.rawValue + "模块")
    }

    private var header: some View {
        HStack {
            Label(module.rawValue, systemImage: module.icon).font(.headline)
            Spacer()
            Button("收起" + module.rawValue, systemImage: "xmark") { browser.hideWorkspaceModule(module) }
                .labelStyle(.iconOnly).buttonStyle(AppButtonStyle.borderless)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(theme.chromeBackground)
    }
}

struct InlineWorkspacePreview: NSViewRepresentable {
    let url: URL
    let revision: Pane.ContentVersion

    final class Coordinator {
        var url: URL?
        var revision: Pane.ContentVersion?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        guard let view = QLPreviewView(frame: .zero, style: .normal) else {
            return NSTextField(labelWithString: "快速查看不可用")
        }
        // SwiftUI owns teardown in dismantleNSView, including on window close.
        view.shouldCloseWithWindow = false
        view.autostarts = true
        return view
    }

    func updateNSView(_ node: NSView, context: Context) {
        guard let view = node as? QLPreviewView else { return }
        let state = context.coordinator
        if state.url != url {
            view.previewItem = url as NSURL
        } else if state.revision != revision {
            DirectoryMetrics.event("Preview Refresh")
            view.refreshPreviewItem()
        }
        state.url = url
        state.revision = revision
    }

    static func dismantleNSView(_ node: NSView, coordinator: Coordinator) {
        (node as? QLPreviewView)?.close()
    }
}

struct WorkspaceModuleEditor: View {
    let browser: Browser
    @Environment(\.dismiss) private var dismiss
    @State private var draft = WorkspaceModuleLayout.productDefault
    @State private var original = WorkspaceModuleLayout.productDefault
    @State private var initialWorkspace: UUID?
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("工作区模块布局").font(.title2)
            if let workspace = browser.library.namedWorkspaces.first(where: { $0.id == browser.workspaceID }) {
                Text(workspace.name).font(.caption).foregroundStyle(.secondary)
            } else {
                Text("当前工作区").font(.caption).foregroundStyle(.secondary)
            }
            Form {
                ForEach(WorkspaceModule.allCases) { module in
                    Picker(selection: placement(module)) {
                        ForEach(ModulePlacement.allCases) { Text($0.rawValue).tag($0) }
                    } label: {
                        Label(module.rawValue, systemImage: module.icon)
                    }
                    .accessibilityLabel(module.rawValue + "位置")
                }
            }
            .formStyle(.columns)
            HStack(alignment: .top, spacing: 16) {
                order(.right)
                order(.bottom)
            }
            if let issue { Text(issue).font(.caption).foregroundStyle(.red) }
            Spacer(minLength: 4)
            HStack {
                Button("恢复默认布局") { draft = .productDefault }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    guard browser.workspaceID == initialWorkspace else {
                        issue = "当前工作区已切换，请重新打开布局编辑器。"
                        return
                    }
                    if let id = initialWorkspace {
                        guard let workspace = browser.library.namedWorkspaces.first(where: { $0.id == id }),
                              (workspace.snapshot.moduleLayout ?? .productDefault) == original else {
                            issue = "工作区布局已更新或移除，请重新打开布局编辑器。"
                            return
                        }
                    }
                    browser.configureWorkspaceModules(draft, clearTransient: true)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540, height: 360)
        .onAppear {
            initialWorkspace = browser.workspaceID
            if let workspace = browser.library.namedWorkspaces.first(where: { $0.id == initialWorkspace }) {
                original = workspace.snapshot.moduleLayout ?? .productDefault
            } else {
                original = browser.workspaceModules
            }
            draft = original
        }
    }

    private func placement(_ module: WorkspaceModule) -> Binding<ModulePlacement> {
        Binding(get: { draft.placement(of: module) }, set: { draft.setPlacement($0, for: module) })
    }

    private func order(_ placement: ModulePlacement) -> some View {
        let modules = draft.modules(in: placement)
        return VStack(alignment: .leading, spacing: 5) {
            Text(placement.rawValue + "模块").font(.headline)
            if modules.isEmpty {
                Text("无模块").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(modules) { module in
                HStack {
                    Label(module.rawValue, systemImage: module.icon)
                    Spacer()
                    Button((placement == .bottom ? "左移" : "上移") + module.rawValue,
                           systemImage: placement == .bottom ? "arrow.left" : "arrow.up") { draft.move(module, by: -1) }
                        .labelStyle(.iconOnly).disabled(!draft.canMove(module, by: -1))
                    Button((placement == .bottom ? "右移" : "下移") + module.rawValue,
                           systemImage: placement == .bottom ? "arrow.right" : "arrow.down") { draft.move(module, by: 1) }
                        .labelStyle(.iconOnly).disabled(!draft.canMove(module, by: 1))
                }
                .buttonStyle(AppButtonStyle.borderless)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
