import SwiftUI

struct ToolbarEditor: View {
    let browser: Browser?
    @State private var session: LayoutDraft
    @State private var workspaceOnly = false
    @State private var query = ""
    private enum WidthMode: String, CaseIterable { case current = "当前", narrow = "窄窗口", custom = "自定义" }
    @State private var mode = WidthMode.current
    @State private var customWidth = 900.0
    @State private var measured: CGFloat?
    @State private var split = false
    @State private var reasons: [String: String] = [:]
    private var width: CGFloat {
        switch mode {
        case .current: measured ?? 900
        case .narrow: 590
        case .custom: min(16000, max(120, customWidth))
        }
    }
    private var minimum: CGFloat {
        max(browser?.minimumToolbarArea(split: split) ?? 437, draft.minimumWidthForLayoutGroups)
    }
    @State private var dragToken = UUID().uuidString

    init(browser: Browser?) {
        let browser = browser ?? FileBrowserRequests.shared.visibleBrowser
        self.browser = browser
        _split = State(initialValue: browser?.tab.split ?? false)
        _measured = State(initialValue: browser?.toolbarMeasure?.bounds.width)
        _session = State(initialValue: LayoutDraft(workspaceID: browser?.workspaceID))
    }

    private var target: LayoutDraft.Target { .init(workspace: workspaceOnly, object: nil) }
    private var draft: ToolbarLayout {
        get { session.toolbar(target) }
        nonmutating set { session.edit(target, from: .toolbar(draft), to: .toolbar(newValue)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自定工具栏").font(.title2)
            HStack {
                Picker("按钮样式", selection: Binding(get: { draft.style }, set: { draft.style = $0 })) {
                    ForEach(ToolbarLayout.Style.allCases) { Text($0.title).tag($0) }
                }.frame(width: 200)
                Picker("模拟", selection: $split) {
                    Text("单窗格").tag(false)
                    Text("双窗格").tag(true)
                }.pickerStyle(.segmented).frame(width: 200)
                Text("命令可用性取决于实际选区").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Picker("试览宽度", selection: $mode) {
                    ForEach(WidthMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).frame(width: 282)
                if mode == .custom {
                    TextField("宽度", value: $customWidth, format: .number.grouping(.never)).frame(width: 74).accessibilityLabel("自定义试览宽度")
                }
                if mode == .current && measured == nil { Text("示例宽度") }
                Text("\(Int(width)) pt").monospacedDigit()
                if width < minimum { Text("极窄模拟 · 最小 \(Int(minimum)) pt").foregroundStyle(.orange) }
            }
            LayoutScopePicker(session: session, target: target, local: $workspaceOnly)
            HSplitView {
                VStack(alignment: .leading) {
                    TextField("搜索可添加命令", text: $query).accessibilityLabel("搜索可添加命令")
                    List {
                        ForEach(ToolbarLayout.catalog.filter(matches), id: \.self) { key in
                            HStack {
                                Text(toolbarCommandName(key))
                                Spacer()
                                Button("添加 \(toolbarCommandName(key))", systemImage: "plus") {
                                    draft.items.append(ToolbarItem(key))
                                }.labelStyle(.iconOnly).disabled(draft.items.contains { $0.key == key })
                            }
                        }
                    }.buttonStyle(AppButtonStyle.borderless)
                    HStack {
                        Button("加分隔线") { draft.items.append(.init(kind: .separator)) }
                        Button("加弹性间距") { draft.items.append(.init(kind: .flexibleSpace)) }
                    }
                }.frame(minWidth: 245).padding(8)
                VStack(alignment: .leading) {
                    Text("当前顺序").font(.headline)
                    let fit = draft.fitted(to: width, split: split)
                    List(draft.items) { item in editorRow(item, fit: fit) }
                }.frame(minWidth: 340).padding(8)
            }
            ScrollView(.horizontal) { preview }.frame(height: 62)
            LayoutFooter(session: session)
        }
        .padding(18)
        .frame(width: 790, height: 600)
        .onAppear {
            session.visit(target)
            updateReasons()
        }
        .onChange(of: target) { _, value in session.visit(value) }
        .onChange(of: draft.commandIDs) { _, _ in updateReasons() }
    }

    private func updateReasons() {
        reasons = browser?.toolbarCommands(for: draft).compactMapValues(\.reason) ?? [:]
    }

    private func editorRow(_ item: ToolbarItem, fit: ToolbarLayout.Fit) -> some View {
        let unknown = item.key.map { !ToolbarLayout.catalog.contains($0) } == true
        return HStack {
            VStack(alignment: .leading) {
                Text(label(item)).lineLimit(1)
                if let key = item.key, let reason = reasons[key] {
                    Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(reason)
                }
            }
            Text(unknown ? "未知命令 · 保留" : fit.destination(item).rawValue).foregroundStyle(.secondary)
            Spacer()
            Button("上移 \(label(item))", systemImage: "arrow.up") { shift(item.id, -1) }
                .labelStyle(.iconOnly).disabled(index(item.id) == 0)
            Button("下移 \(label(item))", systemImage: "arrow.down") { shift(item.id, 1) }
                .labelStyle(.iconOnly).disabled(index(item.id) == draft.items.count - 1)
            Button("移除 \(label(item))", systemImage: "minus.circle") {
                draft.items.removeAll { $0.id == item.id }
            }.labelStyle(.iconOnly).disabled(item.key.map { !ToolbarLayout.catalog.contains($0) } == true)
        }
        .buttonStyle(AppButtonStyle.borderless)
        .contentShape(Rectangle())
        .draggable(dragToken + "/" + item.id.uuidString)
        .dropDestination(for: String.self) { values, _ in
            let prefix = dragToken + "/"
            guard values.count == 1, let value = values.first, value.hasPrefix(prefix),
                  let dragged = UUID(uuidString: String(value.dropFirst(prefix.count))), dragged != item.id,
                  let source = index(dragged), let target = index(item.id) else { return false }
            var layout = draft
            let moving = layout.items.remove(at: source)
            layout.items.insert(moving, at: target)
            draft = layout
            return true
        }
    }

    private var preview: some View {
        let state = draft.fitted(to: width, split: split)
        return HStack(spacing: 4) {
            ForEach(state.visible) { item in
                switch item.kind {
                case .separator:
                    Divider().opacity(0.5).frame(height: 24)
                        .frame(width: draft.width(of: item, compressed: state.compressed))
                case .flexibleSpace: Spacer(minLength: draft.width(of: item, compressed: state.compressed))
                case .command:
                    if let group = item.key.flatMap(ToolbarLayoutGroup.init(rawValue:)) {
                        ToolbarLayoutButtons(group: group, style: draft.style, commands: [:], browser: nil)
                    } else {
                        let title = label(item)
                        let width = draft.width(of: item)
                        HStack(spacing: 0) {
                            ToolbarButtonLabel(title: toolbarButtonTitle(item.key, commandTitle: title),
                                               icon: toolbarCommandIcon(item.key),
                                               width: item.key == "folder" ? width - ToolbarLayout.newMenuWidth : width)
                                .opacity(item.key.flatMap { reasons[$0] } != nil ? 0.52 : 1)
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
                    ForEach(Array(state.menu.enumerated()), id: \.offset) { _, entry in
                        switch entry {
                        case .command(let key): Text(toolbarCommandName(key))
                        case .heading(let title): Text(title).bold()
                        case .separator: Divider()
                        }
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
    }
}
