import SwiftUI

struct MenuEditorRequest: Identifiable {
    let id = UUID()
    let object: MenuObject
    let previewParts: MenuParts
}

struct MenuEditor: View {
    let workspaceID: UUID?
    let request: MenuEditorRequest?
    @Environment(\.dismiss) private var dismiss
    @Bindable private var library = Library.shared
    @State private var object = MenuObject.file
    @State private var workspaceOnly = false
    @State private var draft: [MenuPlacement] = []
    @State private var preview = PreviewScenario.current
    @State private var reset = false

    private enum PreviewScenario: String, CaseIterable, Identifiable {
        case current = "当前对象", multi = "3 项多选", readOnly = "只读", empty = "未选择"
        var id: Self { self }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("自定右键菜单").font(.title2)
            HStack {
                Picker("对象", selection: $object) {
                    ForEach(MenuObject.allCases) { Text($0.rawValue).tag($0) }
                }.frame(maxWidth: 300)
                if workspaceID != nil { Toggle("仅覆盖本工作区", isOn: $workspaceOnly) }
                Spacer()
                Button("恢复默认") { draft = defaultPlacements(for: object); reset = true }
            }
            HSplitView {
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(MenuSection.allCases) { section in
                            Text(section.rawValue).font(.headline)
                            ForEach(draft.filter { $0.section == section }) { item in
                                placementRow(item)
                            }
                        }
                    }
                    .padding(8)
                }
                .frame(minWidth: 375)
                VStack(alignment: .leading, spacing: 8) {
                    Picker("预览", selection: $preview) {
                        ForEach(PreviewScenario.allCases) { Text($0.rawValue).tag($0) }
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            let placements = previewPlacements
                            let first = placements.filter { $0.section == .primary && $0.id != "trash" && shouldPreview($0) }
                            previewGroup(first)
                            if let trash = placements.first(where: { $0.id == "trash" && $0.section == .primary && shouldPreview($0) }) {
                                Divider()
                                previewRow(trash)
                            }
                            let more = placements.filter { $0.section == .more && shouldPreview($0) }
                            Divider()
                            Text("更多").font(.headline)
                            VStack(alignment: .leading, spacing: 6) {
                                previewGroup(more)
                                Text("自定义此菜单…")
                            }
                            .padding(.leading, 8)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8).frame(minWidth: 240)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    library.saveMenu(reset && !workspaceOnly ? nil : draft, for: object, workspaceID: workspaceOnly ? workspaceID : nil)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18).frame(width: 700, height: 540)
        .onAppear { object = request?.object ?? .file; loadDraft() }
        .onChange(of: object) { _, _ in loadDraft() }
        .onChange(of: workspaceOnly) { _, _ in loadDraft() }
    }

    private func placementRow(_ placement: MenuPlacement) -> some View {
        HStack {
            Text(label(placement.id)).lineLimit(1)
            Spacer()
            Picker("位置", selection: Binding(get: { placement.section }, set: { section in
                draft.removeAll { $0.id == placement.id }
                draft.append(MenuPlacement(id: placement.id, section: section))
                reset = false
            })) {
                ForEach(MenuSection.allCases) { Text($0.rawValue).tag($0) }
            }.labelsHidden().fixedSize()
                .disabled(object.fixedSection(for: placement.id) != nil)
            Button("上移 \(label(placement.id))", systemImage: "arrow.up") { move(placement, by: -1) }
                .labelStyle(.iconOnly).disabled(neighbor(placement, -1) == nil)
            Button("下移 \(label(placement.id))", systemImage: "arrow.down") { move(placement, by: 1) }
                .labelStyle(.iconOnly).disabled(neighbor(placement, 1) == nil)
        }
        .buttonStyle(AppButtonStyle.borderless)
    }

    private func previewRow(_ placement: MenuPlacement) -> some View {
        let command = currentCommand(placement.id)
        let reason = restriction(placement.id) ?? (preview == .current ? command?.reason : nil)
        return VStack(alignment: .leading, spacing: 1) {
            HStack {
                let title = preview == .multi && ["copy", "cut"].contains(placement.id) ? "\(menuCommandName(placement.id)) 3 项" : label(placement.id)
                if let icon = (preview == .multi ? MenuObject.selection : object).primaryFileActionIcon(placement.id) {
                    Label(title, systemImage: icon)
                } else {
                    Text(title)
                }
                Spacer(minLength: 1)
                if let hint = command?.hint, !hint.isEmpty { Text(hint).font(.caption.monospaced()) }
            }
            if let reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }.foregroundStyle(reason == nil ? Color.primary : Color.secondary)
    }

    private func currentCommand(_ id: String) -> FileCommand? {
        request?.object == object ? request?.previewParts.all.first { $0.key == id } : nil
    }

    private func shouldPreview(_ placement: MenuPlacement) -> Bool {
        preview != .current || request?.object != object || request?.previewParts.all.isEmpty == true || currentCommand(placement.id) != nil
    }

    private var previewPlacements: [MenuPlacement] {
        let sample: MenuObject
        switch preview {
        case .multi: sample = .selection
        case .empty: sample = .background
        default: sample = object
        }
        return sample == object ? draft : placements(for: sample)
    }

    private func previewGroup(_ items: [MenuPlacement]) -> some View {
        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
            if index > 0, ContextCommandGroup(key: items[index - 1].id) != ContextCommandGroup(key: item.id) { Divider() }
            previewRow(item)
        }
    }

    private func label(_ id: String) -> String { currentCommand(id)?.title ?? menuCommandName(id) }

    private func restriction(_ id: String) -> String? {
        if preview == .readOnly {
            if ["rename", "trash", "cut", "moveAcross", "moveTo"].contains(id) { return "来源只读或无写入权限" }
            if ["folder", "text", "paste"].contains(id) { return "目标只读或无写入权限" }
        }
        if preview == .empty, ["open", "preview", "copy", "cut", "rename", "trash", "collect", "copyAcross", "moveAcross"].contains(id) {
            return "请先选择项目"
        }
        if preview == .multi, ["openWith", "defaultOpenWith", "info", "extract"].contains(id) { return "请选择一个项目" }
        return nil
    }

    private func neighbor(_ item: MenuPlacement, _ delta: Int) -> (Int, Int)? {
        let group = draft.indices.filter { draft[$0].section == item.section }
        guard let index = group.firstIndex(where: { draft[$0].id == item.id }), group.indices.contains(index + delta) else { return nil }
        return (group[index], group[index + delta])
    }

    private func move(_ item: MenuPlacement, by delta: Int) {
        if let (source, destination) = neighbor(item, delta) {
            draft.swapAt(source, destination)
            reset = false
        }
    }

    private func defaultPlacements(for object: MenuObject) -> [MenuPlacement] {
        guard request?.object == object, let parts = request?.previewParts, !parts.all.isEmpty else { return object.defaults }
        let actual = (parts.primary + parts.last).compactMap { command in
            command.key.map { MenuPlacement(id: $0, section: .primary) }
        } + parts.more.compactMap { command in
            command.key.map { MenuPlacement(id: $0, section: .more) }
        }
        var seen = Set<String>()
        return (actual + object.defaults).filter { seen.insert($0.id).inserted }
    }

    private func placements(for object: MenuObject) -> [MenuPlacement] {
        let defaults = defaultPlacements(for: object)
        let stored = library.effectiveMenu(object, workspaceID: workspaceOnly ? workspaceID : nil) ?? []
        let known = Set(defaults.map(\.id))
        var seen = Set<String>()
        return (stored + defaults).filter { known.contains($0.id) && seen.insert($0.id).inserted }
    }

    private func loadDraft() {
        draft = placements(for: object)
        reset = false
    }
}

func menuCommandName(_ id: String) -> String {
    if id.hasPrefix("column."), let column = DetailColumn(rawValue: String(id.dropFirst("column.".count))) {
        return column.title + "列"
    }
    let names: [String: String] = [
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
