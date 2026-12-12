import SwiftUI

struct WorkspacesSheet: View {
    let browser: Browser
    @State private var name = ""
    @State private var selection: UUID?

    private var existing: [NamedWorkspace] { browser.library.namedWorkspaces }
    private var selected: NamedWorkspace? { existing.first { $0.id == selection } }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameConflict: Bool {
        existing.contains { $0.id != selection && $0.name.localizedCaseInsensitiveCompare(trimmedName) == .orderedSame }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("工作区").font(.title2)
            Text("保存当前标签、双窗格位置、视图和模块布局。").foregroundStyle(.secondary)
            List(selection: $selection) {
                ForEach(existing) { workspace in
                    HStack {
                        Label(workspace.name, systemImage: "rectangle.on.rectangle")
                        Spacer()
                        Text("\(workspace.snapshot.tabs.count) 个标签").foregroundStyle(.secondary)
                    }
                    .tag(workspace.id)
                }
            }
            .overlay {
                if existing.isEmpty { Text("暂无已保存的工作区").foregroundStyle(.secondary).allowsHitTesting(false) }
            }
            HStack {
                Button("打开工作区") { if let selected { browser.openWorkspace(selected) } }.disabled(selected == nil)
                Button("移除工作区") {
                    if let selection { browser.removeWorkspace(selection) }
                    selection = nil
                }.disabled(selected == nil)
                Spacer()
                Button("新建名称") { selection = nil; name = "" }
            }
            TextField("工作区名称", text: $name)
            if nameConflict { Text("已有工作区使用此名称。").font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("关闭") { browser.showingWorkspaces = false }.keyboardShortcut(.cancelAction)
                Button(selected == nil ? "保存当前工作区" : "更新为当前工作区") {
                    browser.saveNamedWorkspace(trimmedName, replacing: selection)
                    selection = browser.workspaceID
                    browser.showingWorkspaces = false
                }
                .disabled(trimmedName.isEmpty || nameConflict)
            }
        }
        .padding(20)
        .frame(width: 505, height: 365)
        .onChange(of: selection) { _, _ in name = selected?.name ?? "" }
    }
}
