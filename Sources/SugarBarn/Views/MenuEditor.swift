import SwiftUI

struct MenuEditorRequest: Identifiable {
    let id = UUID()
    let object: MenuObject
    let previewParts: PreviewMenu?
}

struct MenuEditor: View {
    let request: MenuEditorRequest?
    @State private var session: LayoutDraft
    @State private var object: MenuObject
    @State private var workspaceOnly = false
    @State private var sample: MenuObject?
    @State private var filter: MenuSection?
    @State private var query = ""
    @State private var readOnly = false
    @State private var split = false

    init(workspaceID: UUID?, request: MenuEditorRequest?) {
        self.request = request
        _object = State(initialValue: request?.object ?? .file)
        _session = State(initialValue: LayoutDraft(workspaceID: workspaceID))
    }

    private var target: LayoutDraft.Target { .init(workspace: workspaceOnly, object: object) }
    private var previewTarget: LayoutDraft.Target { .init(workspace: workspaceOnly, object: sample ?? object) }
    private var scene: PreviewMenu? { object == request?.object ? request?.previewParts : nil }
    private var draft: [MenuPlacement] {
        object.placements(stored: session.menu(target), scene: scene ?? MenuScenario(object: object).parts)
    }

    private func change(_ action: (inout [MenuPlacement]) -> Void) {
        let base = draft
        var next = base
        action(&next)
        session.edit(target, from: .menu(base), to: .menu(next))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("自定右键菜单").font(.title2)
            LayoutScopePicker(session: session, target: target, local: $workspaceOnly)
            Divider()
            HSplitView {
                VStack(alignment: .leading, spacing: 9) {
                    Picker("编辑对象", selection: $object) {
                        ForEach(MenuObject.allCases) { Text($0.rawValue).tag($0) }
                    }
                    TextField("搜索命令", text: $query).accessibilityLabel("搜索菜单命令")
                    Picker("位置", selection: $filter) {
                        Text("全部").tag(MenuSection?.none)
                        ForEach(MenuSection.allCases) { Text($0.rawValue).tag(Optional($0)) }
                    }.pickerStyle(.segmented).labelsHidden()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            let items = draft
                            ForEach(MenuSection.allCases) { section in
                                let rows = items.filter {
                                    $0.section == section && (query.isEmpty || label($0.id).localizedCaseInsensitiveContains(query))
                                }
                                if !rows.isEmpty && (filter == nil || filter == section) {
                                    Text(section.rawValue).font(.headline)
                                    ForEach(rows) { row($0, items: items) }
                                }
                            }
                        }.padding(4)
                    }
                }.frame(minWidth: 392).padding(.trailing, 10)
                preview.frame(minWidth: 300).padding(.leading, 10)
            }
            LayoutFooter(session: session)
        }
        .padding(18).frame(width: 824, height: 586)
        .onAppear { session.visit(target) }
        .onChange(of: target) { _, key in session.visit(key) }
        .onChange(of: previewTarget) { _, key in session.visit(key) }
    }

    private func label(_ id: String) -> String {
        scene?.all.first { $0.key == id }?.title ?? menuCommandName(id)
    }

    private func row(_ item: MenuPlacement, items: [MenuPlacement]) -> some View {
        let fixed = object.fixedSection(for: item.id)
        let unknown = !object.editableKeys.contains(item.id)
        let reason = unknown ? "扩展或动态项目，保留原值" : fixed.map { "固定在" + $0.rawValue + "，可在组内排序" }
        let indexes = items.indices.filter { items[$0].section == item.section && object.editableKeys.contains(items[$0].id) }
        let position = indexes.firstIndex { items[$0].id == item.id }
        return HStack {
            Text(label(item.id)).lineLimit(1).help(label(item.id))
            Spacer()
            if let reason {
                Label(unknown ? "保留" : item.section.rawValue, systemImage: "lock")
                    .foregroundStyle(.secondary).focusable().help(reason)
                    .accessibilityLabel(label(item.id) + "，" + reason)
            } else {
                Picker("位置", selection: Binding(get: { item.section }, set: { section in
                    change { list in
                        if let index = list.firstIndex(where: { $0.id == item.id }) {
                            list[index] = MenuPlacement(id: item.id, section: section)
                        }
                    }
                })) {
                    ForEach(MenuSection.allCases) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize().accessibilityLabel(label(item.id) + "位置")
            }
            ForEach([-1, 1], id: \.self) { delta in
                let enabled = position.map { indexes.indices.contains($0 + delta) } == true
                Button((delta < 0 ? "上移" : "下移") + label(item.id), systemImage: delta < 0 ? "arrow.up" : "arrow.down") {
                    guard let position, enabled else { return }
                    change { $0.swapAt(indexes[position], indexes[position + delta]) }
                }.disabled(!enabled).labelStyle(.iconOnly)
            }
        }.buttonStyle(AppButtonStyle.borderless)
    }

    private var preview: some View {
        let selected = sample ?? object
        let actual = sample == nil ? scene : nil
        let scenario = MenuScenario(object: selected, readOnly: readOnly, split: split)
        let parts = (actual ?? scenario.parts).arranged(for: selected, configuration: session.menu(previewTarget),
                                                        key: { $0.key }, destructive: { $0.destructive })
        return VStack(alignment: .leading, spacing: 9) {
            Picker("预览对象", selection: $sample) {
                Text("随编辑对象 · " + object.rawValue).tag(MenuObject?.none)
                ForEach(MenuObject.allCases) { Text($0 == .selection ? "多选 3 项" : $0.rawValue).tag(Optional($0)) }
            }
            HStack {
                if actual == nil {
                    Text("模拟 · \(scenario.remote ? "远程" : "本地") · \(scenario.count) 项")
                    Toggle("只读", isOn: $readOnly)
                    Toggle("双窗格", isOn: $split)
                } else {
                    Text("实际菜单 · 打开时的状态")
                }
            }.font(.callout).foregroundStyle(.secondary)
            if selected != object {
                Button("编辑此对象") { object = selected; query = ""; filter = nil }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    group(parts.primary)
                    if !parts.last.isEmpty {
                        if !parts.primary.isEmpty { Divider() }
                        group(parts.last)
                    }
                    if !parts.primary.isEmpty || !parts.last.isEmpty { Divider() }
                    Text("更多").font(.headline)
                    VStack(alignment: .leading, spacing: 7) {
                        group(parts.more)
                        if let last = parts.more.last, ContextCommandGroup(key: last.key) != .organize { Divider() }
                        Text("自定义此菜单…")
                    }.padding(.leading, 10)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(5)
            }
        }
    }

    private func group(_ items: [MenuPreviewItem]) -> some View {
        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
            if index > 0, ContextCommandGroup(key: items[index - 1].key) != ContextCommandGroup(key: item.key) { Divider() }
            HStack {
                Text(item.title)
                Spacer()
                if !item.hint.isEmpty { Text(item.hint).font(.caption.monospaced()) }
            }.foregroundStyle(item.reason == nil ? Color.primary : Color.secondary)
            if let reason = item.reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

func menuCommandName(_ id: String) -> String {
    if id.hasPrefix("column."), let column = DetailColumn(rawValue: String(id.dropFirst("column.".count))) {
        return column.title + "列"
    }
    let names: [String: String] = [
        "gitStatus": "Git 状态…", "externalDiff": "外部比较…", "checksum": "计算校验和…",
        "open": "打开", "preview": "快速查看", "path": "复制路径", "collect": "加入暂存区", "rename": "重命名",
        "openWith": "选择本次打开方式…", "defaultOpenWith": "选择类型打开方式…", "copy": "复制", "cut": "剪切", "share": "共享…", "inspector": "检查器",
        "info": "获取信息", "finderInfo": "显示简介", "reveal": "在访达中显示", "favorite": "加入收藏", "compress": "压缩…", "extract": "解压至…",
        "copyAcross": "复制到另一侧", "moveAcross": "移动到另一侧", "trash": "移入废纸篓", "newTab": "在新标签打开",
        "otherPane": "在另一窗格打开", "terminal": "在此处打开终端", "pin": "固定到快速访问", "paste": "粘贴到目录",
        "systemTerminal": "在系统终端中打开", "folder": "新建文件夹", "refresh": "刷新", "text": "新建空白文本文件",
        "hidden": "显示隐藏项", "locate": "打开所在目录并选中", "up": "上移", "down": "下移", "unpin": "取消固定",
        "eject": "推出", "reconnect": "在系统中连接", "removeOffline": "移除离线入口", "editLibrary": "编辑资料库…",
        "mount": "挂载系统卷", "openMount": "在访达中打开", "mountPath": "复制本机卷路径", "mountTerminal": "在本机终端打开卷",
        "legacySCP": "旧 SCP 传输已知路径…", "connect": "连接", "disconnect": "断开连接",
        "editMapping": "编辑映射…", "disableMapping": "启用或停用映射",
        "removeLibrary": "移除资料库", "copyTo": "复制至…", "moveTo": "移动至…", "relocate": "重新定位…",
        "removeStack": "移出暂存区", "copyName": "复制名称", "duplicateTab": "复制标签", "closeOthers": "关闭其他标签",
        "closeTab": "关闭标签", "resetColumns": "恢复列宽", "sort.name": "按名称排序", "sort.type": "按类型排序",
        "sort.size": "按大小排序", "sort.modified": "按修改时间排序", "sort.location": "按所在目录排序",
        "defaultColumns": "使用默认显示列",
        "download": "下载到本机…", "upload": "上传到此目录…", "scpAddress": "复制 SCP 地址",
        "sftpAddress": "复制 SFTP URL",
        "group.none": "不分组", "group.type": "按类型分组"
    ]
    return names[id] ?? id
}
