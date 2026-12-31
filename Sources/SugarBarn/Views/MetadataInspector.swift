import FileCore
import SwiftUI

struct PermissionRequest: Identifiable {
    let id = UUID()
    let references: [FileReference]
}

struct MetadataInspector: View {
    let browser: Browser
    @Environment(\.appTheme) private var theme
    @State private var metadata: SelectionMetadata?
    @State private var loadedSelection: InspectorSelection?
    @State private var loadedReferences: [FileReference] = []
    @State private var tag = ""
    @State private var editing = false
    @State private var outcome: MetadataChangeResult?

    private var entries: [FileEntry] { browser.pane.selected }
    private var typedTag: String { tag.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var selection: InspectorSelection {
        InspectorSelection(pane: browser.pane.id, paths: entries.map(\.id),
                           revisions: entries.map { browser.pane.fileAttributeRevisions[$0.id, default: 0] })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("检查器").font(.headline)
                    Spacer()
                    Button("关闭检查器", systemImage: "xmark") { browser.inspectorCommand().perform() }
                        .labelStyle(.iconOnly).buttonStyle(AppButtonStyle.borderless)
                }
                Divider()
                if entries.isEmpty {
                    Text("选择要检查的项目").foregroundStyle(.secondary)
                } else if let metadata, loadedSelection == selection {
                    properties(metadata)
                    Divider()
                    tagControls(metadata.tags)
                    Button("专业权限…") {
                        browser.permissionRequest = PermissionRequest(references: loadedReferences)
                    }
                    .disabled(editing)
                    if !metadata.failures.isEmpty {
                        MetadataFailures(failures: metadata.failures)
                    }
                } else {
                    ProgressView("正在读取属性…").controlSize(.small)
                }
            }
            .padding(14)
        }
        .background(theme.palette == nil ? Color.clear : theme.controlColor)
        .inspectorColumnWidth(min: 225, ideal: 275, max: 395)
        .task(id: selection) {
            let selection = selection
            let references = references()
            metadata = nil
            tag = ""
            guard !references.isEmpty else { return }
            do {
                let result = try await FileWorker.run { FileMetadata.inspect(references) }
                try Task.checkCancellation()
                metadata = result
                loadedSelection = selection
                loadedReferences = references
            } catch {}
        }
        .sheet(isPresented: Binding(get: { outcome != nil }, set: { if !$0 { outcome = nil } })) {
            if let outcome { MetadataOutcomeSheet(outcome: outcome) }
        }
    }

    @ViewBuilder
    private func properties(_ metadata: SelectionMetadata) -> some View {
        if entries.count == 1, let entry = entries.first {
            HStack {
                Image(nsImage: IconCache.icon(for: entry)).resizable().frame(width: 32, height: 32)
                Text(entry.name).font(.headline).textSelection(.enabled).lineLimit(2)
            }
            info("类型", entry.type)
            info("大小", entry.sizeLabel)
            if let modified = entry.modified { info("修改时间", modified.formatted()) }
            info("位置", entry.url.path)
            if metadata.imageDimensions.count == 2 {
                info("图片尺寸", "\(metadata.imageDimensions[0]) × \(metadata.imageDimensions[1]) px")
            }
            if let permissions = metadata.permissions { info("权限", permissions) }
        } else {
            Text("已选 \(entries.count) 项")
            let total = ByteCountFormatter.string(fromByteCount: metadata.totalBytes, countStyle: .file)
            info(metadata.failures.isEmpty ? "总大小" : "可读取项目总大小", total)
        }
    }

    private func info(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private func tagControls(_ tags: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Finder 标签").font(.subheadline.weight(.semibold))
            ForEach(tags, id: \.self) { name in
                HStack {
                    Label(name, systemImage: "tag").textSelection(.enabled)
                    Spacer()
                    Button("移除标签 \(name)", systemImage: "minus.circle") { edit(name, add: false) }
                        .labelStyle(.iconOnly).buttonStyle(AppButtonStyle.borderless)
                }
            }
            TextField("输入标签名称", text: $tag)
                .onSubmit { if !typedTag.isEmpty && !editing { edit(typedTag, add: true) } }
            HStack {
                Button("添加标签") { edit(typedTag, add: true) }
                if entries.count > 1 {
                    Button("移除标签") { edit(typedTag, add: false) }
                }
            }
            .disabled(typedTag.isEmpty)
        }
        .disabled(editing)
    }

    private func references() -> [FileReference] { entries.map { FileReference($0.url) } }

    private func edit(_ tag: String, add: Bool) {
        let targets = loadedReferences
        editing = true
        Task {
            defer { editing = false }
            do {
                let result = try await FileWorker.run { FileMetadata.editTag(tag, add: add, references: targets) }
                if result.completed > 0 {
                    browser.operations.notice = OperationNotice(title: "已更新 \(result.completed) 项的 Finder 标签")
                    DirectoryChanges.shared.submit(DirectoryChange(paths: targets.map { $0.location.url },
                                                                  effect: .attributes, immediate: true))
                }
                if !result.failures.isEmpty { outcome = result }
            } catch { showError("无法编辑标签", error.localizedDescription) }
        }
    }

    private struct InspectorSelection: Hashable {
        let pane: UUID
        let paths: [String]
        let revisions: [Int]
    }
}

struct PermissionsSheet: View {
    let browser: Browser
    let request: PermissionRequest
    @Environment(\.dismiss) private var dismiss
    @State private var recursive = false
    @State private var preview: PermissionPreview?
    @State private var previewedRecursion: Bool?
    @State private var change = PermissionChange()
    @State private var applying = false
    @State private var result: MetadataChangeResult?

    private enum Edit: String, CaseIterable, Identifiable {
        case keep = "保留", grant = "开启", remove = "关闭"
        var id: Self { self }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("专业权限").font(.title2)
            if let result {
                Text("已处理 \(result.completed) 项 · \(result.failures.count) 项失败或跳过")
                MetadataFailures(failures: result.failures)
                Spacer()
                HStack {
                    Spacer()
                    Button("关闭") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            } else {
                controls
                scopePreview
                HStack {
                    Spacer()
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(applying)
                    Button("应用到 \(preview?.targets.count ?? 0) 项", action: apply)
                        .disabled(applying || change.isEmpty || preview?.targets.isEmpty != false || previewedRecursion != recursive)
                }
            }
        }
        .padding(18).frame(width: 640, height: 490)
        .interactiveDismissDisabled(applying)
        .task(id: recursive) { await refreshPreview() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            modeGrid
            HStack {
                Picker("锁定", selection: lockEdit) {
                    ForEach(Edit.allCases) { Text($0.rawValue).tag($0) }
                }.fixedSize()
                Spacer()
                Toggle("递归应用到所选文件夹的内容", isOn: $recursive)
            }
        }.disabled(applying)
    }

    private var modeGrid: some View {
        Grid(alignment: .leading, verticalSpacing: 5) {
            GridRow {
                Text("权限")
                Text("读取")
                Text("写入")
                Text("执行")
            }.font(.caption).foregroundStyle(.secondary)
            permissionRow("所有者", shift: 6)
            permissionRow("群组", shift: 3)
            permissionRow("其他人", shift: 0)
        }
    }

    private var lockEdit: Binding<Edit> {
        Binding(get: {
            guard let locked = change.locked else { return .keep }
            return locked ? .grant : .remove
        }, set: { edit in
            change.locked = edit == .keep ? nil : edit == .grant
        })
    }

    private func permissionRow(_ title: String, shift: Int) -> some View {
        GridRow {
            Text(title)
            bitPicker("\(title)读取", bit: 4 << shift)
            bitPicker("\(title)写入", bit: 2 << shift)
            bitPicker("\(title)执行", bit: 1 << shift)
        }
    }

    private func bitPicker(_ label: String, bit: UInt16) -> some View {
        Picker(label, selection: Binding(get: {
            if change.enabledBits & bit != 0 { return Edit.grant }
            if change.disabledBits & bit != 0 { return Edit.remove }
            return Edit.keep
        }, set: { edit in
            change.enabledBits &= ~bit
            change.disabledBits &= ~bit
            if edit == .grant { change.enabledBits |= bit }
            if edit == .remove { change.disabledBits |= bit }
        })) {
            ForEach(Edit.allCases) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden().fixedSize()
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private var scopePreview: some View {
        if let preview, previewedRecursion == recursive {
            Text("将处理 \(preview.targets.count) 项 · \(preview.failures.count) 项无法处理").font(.headline)
            List {
                ForEach(preview.targets, id: \.location.id) { Text($0.location.url.path).textSelection(.enabled) }
                ForEach(preview.failures) { failure in
                    VStack(alignment: .leading) {
                        Text(failure.path)
                        Text(failure.reason).foregroundStyle(.secondary)
                    }
                    .textSelection(.enabled)
                }
            }
        } else {
            ProgressView("正在预览范围…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func refreshPreview() async {
        let recursive = recursive
        let references = request.references
        do {
            let result = try await FileWorker.run { FileMetadata.previewPermissions(references, recursive: recursive) }
            try Task.checkCancellation()
            preview = result
            previewedRecursion = recursive
        } catch {}
    }

    private func apply() {
        guard let preview, previewedRecursion == recursive, !change.isEmpty else { return }
        let change = change
        applying = true
        Task {
            defer { applying = false }
            do {
                result = try await FileWorker.run { FileMetadata.applyPermissions(change, preview: preview) }
                DirectoryChanges.shared.submit(DirectoryChange(paths: preview.targets.map { $0.location.url },
                                                              effect: .attributes, immediate: true))
            } catch { showError("无法修改权限", error.localizedDescription) }
        }
    }
}

private struct MetadataOutcomeSheet: View {
    let outcome: MetadataChangeResult
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            Text("已处理 \(outcome.completed) 项 · \(outcome.failures.count) 项失败").font(.headline)
            MetadataFailures(failures: outcome.failures)
            Spacer()
            HStack {
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding().frame(width: 480, height: 300)
    }
}

private struct MetadataFailures: View {
    let failures: [MetadataFailure]

    var body: some View {
        ForEach(failures) { failure in
            VStack(alignment: .leading, spacing: 2) {
                Text(failure.path)
                Text(failure.reason).font(.caption).foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
        }
    }
}
