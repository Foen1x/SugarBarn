import SwiftUI

struct ToolbarEditor: View {
    let browser: Browser?
    @Bindable private var library = Library.shared
    @Environment(\.dismiss) private var dismiss
    @State private var workspaceOnly = false
    @State private var draft = ToolbarLayout.productDefault
    @State private var reset = false
    @State private var query = ""
    @State private var width = 590.0
    @State private var dragToken = UUID().uuidString

    private var workspaceID: UUID? { browser?.workspaceID }
    private var target: UUID? { workspaceOnly ? workspaceID : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自定工具栏").font(.title2)
            HStack {
                Picker("按钮样式", selection: $draft.style) {
                    ForEach(ToolbarLayout.Style.allCases) { Text($0.title).tag($0) }
                }.frame(width: 285)
                if workspaceID != nil { Toggle("仅覆盖本工作区", isOn: $workspaceOnly) }
                Spacer()
                Button("恢复默认") { draft = .productDefault; reset = true }
            }
            HSplitView {
                VStack(alignment: .leading) {
                    TextField("搜索可添加命令", text: $query)
                    List {
                        ForEach(ToolbarLayout.catalog.filter(matches), id: \.self) { key in
                            HStack {
                                Text(toolbarCommandName(key))
                                Spacer()
                                Button("添加 \(toolbarCommandName(key))", systemImage: "plus") {
                                    draft.items.append(ToolbarItem(key)); reset = false
                                }.labelStyle(.iconOnly).disabled(draft.items.contains { $0.key == key })
                            }
                        }
                    }.buttonStyle(AppButtonStyle.borderless)
                    HStack {
                        Button("加分隔线") { draft.items.append(.init(kind: .separator)); reset = false }
                        Button("加弹性间距") { draft.items.append(.init(kind: .flexibleSpace)); reset = false }
                    }
                }.frame(minWidth: 245).padding(8)
                VStack(alignment: .leading) {
                    Text("当前顺序").font(.headline)
                    List(draft.items) { item in editorRow(item) }
                }.frame(minWidth: 340).padding(8)
            }
            preview
            HStack {
                Slider(value: $width, in: 270...660, step: 10) { Text("试览宽度") }
                Text("\(Int(width)) pt").monospacedDigit()
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    library.saveToolbar(reset && !workspaceOnly ? nil : draft, workspaceID: target)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 725, height: 555)
        .onAppear { load() }
        .onChange(of: workspaceOnly) { _, _ in load() }
        .onChange(of: draft.style) { _, style in if style != .icons { reset = false } }
    }

    private func editorRow(_ item: ToolbarItem) -> some View {
        HStack {
            Text(label(item)).lineLimit(1)
            Spacer()
            Button("上移 \(label(item))", systemImage: "arrow.up") { shift(item.id, -1) }
                .labelStyle(.iconOnly).disabled(index(item.id) == 0)
            Button("下移 \(label(item))", systemImage: "arrow.down") { shift(item.id, 1) }
                .labelStyle(.iconOnly).disabled(index(item.id) == draft.items.count - 1)
            Button("移除 \(label(item))", systemImage: "minus.circle") {
                draft.items.removeAll { $0.id == item.id }; reset = false
            }.labelStyle(.iconOnly)
        }
        .buttonStyle(AppButtonStyle.borderless)
        .contentShape(Rectangle())
        .draggable(dragToken + "/" + item.id.uuidString)
        .dropDestination(for: String.self) { values, _ in
            let prefix = dragToken + "/"
            guard values.count == 1, let value = values.first, value.hasPrefix(prefix),
                  let dragged = UUID(uuidString: String(value.dropFirst(prefix.count))), dragged != item.id,
                  let source = index(dragged), let target = index(item.id) else { return false }
            let moving = draft.items.remove(at: source)
            draft.items.insert(moving, at: target)
            reset = false
            return true
        }
    }

    private var preview: some View {
        let state = draft.fitted(to: width, split: browser?.tab.split ?? false)
        let commands = browser?.toolbarCommands() ?? [:]
        return HStack(spacing: 4) {
            ForEach(state.visible) { item in
                switch item.kind {
                case .separator:
                    Divider().opacity(0.5).frame(height: 24)
                        .frame(width: draft.width(of: item, compressed: state.compressed))
                case .flexibleSpace: Spacer(minLength: draft.width(of: item, compressed: state.compressed))
                case .command:
                    if let group = item.key.flatMap(ToolbarLayoutGroup.init(rawValue:)) {
                        ToolbarLayoutButtons(group: group, style: draft.style, commands: commands, preview: true)
                    } else {
                        let command = item.key.flatMap { commands[$0] }
                        let title = command?.title ?? label(item)
                        let width = draft.width(of: item)
                        HStack(spacing: 0) {
                            ToolbarButtonLabel(title: toolbarButtonTitle(item.key, commandTitle: title),
                                               icon: command?.icon ?? toolbarCommandIcon(item.key),
                                               width: item.key == "folder" ? width - ToolbarLayout.newMenuWidth : width)
                                .opacity(command?.enabled == false ? 0.52 : 1)
                                .help(title)
                            if item.key == "folder" {
                                ToolbarButtonLabel(title: "选项", icon: "chevron.down", width: ToolbarLayout.newMenuWidth)
                            }
                        }
                    }
                }
            }
            if !state.overflow.isEmpty {
                Menu {
                    ForEach(state.overflow.filter { $0.kind == .command }) { item in
                        Text(item.key.flatMap { commands[$0]?.menuTitle } ?? label(item))
                    }
                } label: {
                    ToolbarButtonLabel(title: "更多", icon: "ellipsis.circle", width: 44)
                }
                .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
            }
            Spacer(minLength: 1)
            ToolbarButtonLabel(title: "自定义", icon: "slider.horizontal.3", width: 44)
        }
        .frame(width: width, height: 46)
        .background(.bar, in: RoundedRectangle(cornerRadius: 5))
    }

    private func matches(_ key: String) -> Bool {
        query.isEmpty || toolbarCommandName(key).localizedCaseInsensitiveContains(query) || key.localizedCaseInsensitiveContains(query)
    }

    private func label(_ item: ToolbarItem) -> String {
        switch item.kind {
        case .command: toolbarCommandName(item.key)
        case .separator: "分隔线"
        case .flexibleSpace: "弹性间距"
        }
    }

    private func index(_ id: UUID) -> Int? { draft.items.firstIndex { $0.id == id } }

    private func shift(_ id: UUID, _ offset: Int) {
        guard let index = index(id), draft.items.indices.contains(index + offset) else { return }
        draft.items.swapAt(index, index + offset)
        reset = false
    }

    private func load() {
        draft = library.effectiveToolbar(workspaceID: target)
        draft.items = draft.items.filter { $0.kind != .command || ($0.key.map(ToolbarLayout.catalog.contains) ?? false) }
        reset = false
    }
}
