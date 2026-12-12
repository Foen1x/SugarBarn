import AppKit
import FileCore
import SwiftUI

struct RemoteMappingsPreferences: View {
    @Bindable private var library = Library.shared
    @State private var editing: RemoteMapping?
    @State private var removing = false

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                Text("目录映射").font(.headline)
                List(library.remoteMappings, selection: $library.selectedRemoteMapID) { mapping in
                    Label(mapping.name, systemImage: "folder.badge.gearshape").tag(mapping.id)
                }
                HStack {
                    Button("新建映射", systemImage: "plus", action: beginNew).labelStyle(.iconOnly).disabled(library.sshConnections.isEmpty)
                    Button("移除映射", systemImage: "minus") { removing = true }
                        .labelStyle(.iconOnly).disabled(library.selectedRemoteMapID == nil)
                    Spacer()
                }.buttonStyle(.borderless)
            }.padding(12).frame(minWidth: 160, idealWidth: 180)
            if let editing {
                RemoteMappingEditor(mapping: editing, save: save, duplicate: duplicate)
                    .id(editing.id).frame(minWidth: 480)
            } else {
                ContentUnavailableView {
                    Label("目录映射", systemImage: "folder.badge.gearshape")
                } description: {
                    Text(library.sshConnections.isEmpty ? "请先保存一份 SSH 连接。" : "选择一个映射或新建映射。")
                } actions: {
                    if library.sshConnections.isEmpty { Button("新建 SSH 连接") { library.editingRemoteMaps = false } }
                    else { Button("新建映射", action: beginNew) }
                }
            }
        }
        .onAppear {
            if library.selectedRemoteMapID == nil, library.newRemoteMapRequest > 0 { beginNew() }
            else { select(library.selectedRemoteMapID) }
        }
        .onChange(of: library.selectedRemoteMapID) { _, id in if let id { select(id) } }
        .onChange(of: library.newRemoteMapRequest) { _, _ in beginNew() }
        .confirmationDialog("移除此目录映射？", isPresented: $removing) {
            Button("移除映射", role: .destructive) {
                guard let mapping = library.remoteMappings.first(where: { $0.id == library.selectedRemoteMapID }) else { return }
                RemoteMounts.shared.release(mapping, then: {
                    library.remoteMappings.removeAll { $0.id == mapping.id }
                    if library.selectedRemoteMapID == mapping.id {
                        library.selectedRemoteMapID = nil
                        editing = nil
                    }
                })
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("服务器上的文件与共享的 SSH 连接会保留。")
        }
    }

    private func select(_ id: UUID?) {
        editing = library.remoteMappings.first { $0.id == id }
    }

    private func beginNew() {
        guard let connection = library.sshConnections.first, let root = try? RemotePath("/") else { return }
        library.selectedRemoteMapID = nil
        editing = RemoteMapping(name: "", connectionID: connection.id, remoteRoot: root)
    }

    private func duplicate(_ mapping: RemoteMapping) {
        var next = mapping
        next.id = UUID()
        next.name += "副本"
        library.selectedRemoteMapID = nil
        editing = next
    }

    private func save(_ mapping: RemoteMapping) {
        if let index = library.remoteMappings.firstIndex(where: { $0.id == mapping.id }) {
            library.remoteMappings[index] = mapping
        } else {
            library.remoteMappings.append(mapping)
        }
        editing = mapping
        library.selectedRemoteMapID = mapping.id
    }
}

private struct RemoteMappingEditor: View {
    @Bindable private var library = Library.shared
    @State private var draft: RemoteMapping
    @State private var path: String
    @State private var pasted = ""
    @State private var browsing = false
    @State private var testingConnection: SSHConnection?
    @State private var error: String?
    @State private var saved: RemoteMapping?
    @State private var previousMount: RemoteMountConfiguration?
    let save: (RemoteMapping) -> Void
    let duplicate: (RemoteMapping) -> Void

    init(mapping: RemoteMapping, save: @escaping (RemoteMapping) -> Void, duplicate: @escaping (RemoteMapping) -> Void) {
        _draft = State(initialValue: mapping)
        _path = State(initialValue: mapping.remoteRoot.absolute)
        self.save = save
        self.duplicate = duplicate
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("远程目录") {
                    TextField("映射名称", text: $draft.name).accessibilityLabel("映射名称")
                    Picker("连接", selection: $draft.connectionID) {
                        ForEach(library.sshConnections) { Text($0.name).tag($0.id) }
                    }
                    HStack {
                        TextField("SFTP 或 SCP 地址", text: $pasted).accessibilityLabel("SFTP 或 SCP 地址")
                        Button("填入", action: prefill).disabled(pasted.isEmpty)
                    }
                    HStack {
                        TextField("远程根目录", text: $path).accessibilityLabel("远程根目录")
                        Button("浏览服务器…") { browsing = true }.disabled(!library.sshConnections.contains { $0.id == draft.connectionID })
                    }
                }
                Section("本机配对") {
                    Button(draft.localRoot?.url.path ?? "选择本机目录…", action: chooseLocal)
                    if draft.localRoot != nil { Button("清除本机配对") { draft.localRoot = nil } }
                    if let root = draft.localRoot?.url, let remote = try? RemotePath(path), let example = try? remote.appending("交付") {
                        LabeledContent("匹配示例") {
                            VStack(alignment: .leading) {
                                Text(root.appendingPathComponent("交付").path)
                                Text(example.absolute)
                            }.textSelection(.enabled)
                        }
                    }
                }
                Section("连接与权限") {
                    Picker("连接时机", selection: $draft.trigger) {
                        ForEach(RemoteMapping.Trigger.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if draft.trigger == .workspace {
                        Picker("工作区", selection: $draft.triggerWorkspaceID) {
                            Text("请选择").tag(UUID?.none)
                            ForEach(library.namedWorkspaces) { Text($0.name).tag(Optional($0.id)) }
                        }
                    }
                    Toggle("以只读方式打开", isOn: $draft.readOnly)
                    Toggle("启用映射", isOn: $draft.enabled)
                }
                Section("系统卷") {
                    let current = library.remoteMappings.first { $0.id == draft.id }
                    let mounts = RemoteMounts.shared
                    Toggle("同时挂载给其他应用", isOn: Binding(get: { draft.mount != nil }, set: { enabled in
                        if enabled {
                            draft.mount = previousMount ?? RemoteMountConfiguration(volumeName: draft.name, mountPoint: nil)
                        } else {
                            previousMount = draft.mount
                            draft.mount = nil
                        }
                    }))
                    if draft.mount != nil {
                        TextField("卷名称", text: Binding(get: { draft.mount?.volumeName ?? "" }, set: { draft.mount?.volumeName = $0 }))
                        Toggle("连接成功时自动挂载", isOn: Binding(get: { draft.mount?.automatically == true },
                                                                     set: { draft.mount?.automatically = $0 }))
                        Button(draft.mount?.mountPoint?.path ?? "选择挂载点…", action: chooseMountPoint)
                        if draft.mount?.mountPoint != nil { Button("使用应用默认挂载点") { draft.mount?.mountPoint = nil } }
                    }
                    if draft.mount != nil || current?.mount != nil {
                        LabeledContent("挂载能力", value: mounts.provider.title)
                        if let current, let url = mounts.verifiedLocation(current) {
                            LabeledContent("实际挂载路径", value: url.path).textSelection(.enabled)
                            Button("在访达中打开") { mounts.openInFinder(current) }
                            Button("推出") { mounts.release(current) }
                        } else if let current, current.mount != nil {
                            let status = mounts.displayStatus(for: current)
                            let waiting = mounts.releasing.contains(current.id)
                            let savedConfiguration = current == draft && current.remoteRoot.absolute == path
                            Text(waiting ? "正在断开或推出" : status.label).font(.caption).foregroundStyle(.secondary)
                            if mounts.canEject(current) {
                                Button("推出") { mounts.release(current) }
                            } else {
                                if !savedConfiguration {
                                    Text("保存更改后可挂载。").font(.caption).foregroundStyle(.secondary)
                                }
                                Button("挂载") { mounts.mount(current) }
                                    .disabled(!savedConfiguration || mounts.mountIssue(current) != nil)
                            }
                        }
                        if !mounts.provider.available {
                            Button("重新检查挂载组件") { mounts.refresh(library.remoteMappings) }
                        }
                    }
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                if let error { Text(error).foregroundStyle(.red) }
                else if saved == draft, saved?.remoteRoot.absolute == path { Text("已保存").foregroundStyle(.secondary) }
                Spacer()
                if library.remoteMappings.contains(where: { $0.id == draft.id }) {
                    Button("复制配置") { duplicate(draft) }
                }
                Button("测试连接…") {
                    testingConnection = library.sshConnections.first { $0.id == draft.connectionID }
                }.disabled((try? RemotePath(path)) == nil || !library.sshConnections.contains { $0.id == draft.connectionID })
                Button("保存映射", action: commit)
            }.padding(12)
        }
        .sheet(isPresented: $browsing) {
            SFTPRootPicker(connection: draft.connectionID, initial: try? RemotePath(path)) { path = $0.absolute }
        }
        .sheet(item: $testingConnection) { connection in
            SSHConnectionEditor(connection: connection, testRoot: path).frame(minWidth: 500, minHeight: 300)
        }
        .onAppear { RemoteMounts.shared.refresh(library.remoteMappings) }
    }

    private func prefill() {
        do {
            let address = try RemoteAddress(pasted.trimmingCharacters(in: .whitespacesAndNewlines))
            let requestedText = pasted
            let existingSelection = draft.connectionID
            let connections = library.sshConnections
            Task {
                let matches = await Task.detached {
                    connections.filter { connection in
                        guard let endpoint = try? connection.resolve(cancel: CancellationFlag()) else { return false }
                        return address.matches(connection: connection, endpoint: endpoint)
                    }
                }.value
                guard requestedText == pasted, existingSelection == draft.connectionID else { return }
                let selected = matches.count == 1 ? matches.first : matches.first(where: { $0.id == existingSelection })
                guard let selected else {
                    error = matches.isEmpty ? "请先保存匹配该地址的 SSH 连接。" : "多个连接符合该地址。请选择要使用的连接，再填入。"
                    return
                }
                draft.connectionID = selected.id
                path = address.path.absolute
                if draft.name.isEmpty { draft.name = address.path.name }
                error = nil
            }
        } catch { self.error = error.localizedDescription }
    }

    private func chooseLocal() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        if panel.runModal() == .OK, let url = panel.url { draft.localRoot = LocationReference(url) }
    }

    private func chooseMountPoint() {
        let panel = NSOpenPanel()
        panel.title = "选择空挂载目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        if panel.runModal() == .OK, let url = panel.url { draft.mount?.mountPoint = url }
    }

    private func commit() {
        do {
            draft.remoteRoot = try RemotePath(path)
            draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if draft.name.isEmpty { draft.name = draft.remoteRoot.name }
            if draft.trigger == .workspace, !library.namedWorkspaces.contains(where: { $0.id == draft.triggerWorkspaceID }) {
                throw FileProblem("请选择触发连接的工作区。")
            }
            guard library.sshConnections.contains(where: { $0.id == draft.connectionID }) else {
                throw FileProblem("请选择已保存的 SSH 连接。")
            }
            if draft.mount != nil { _ = try RemoteMountTarget(mapping: draft) }
            if let existing = library.remoteMappings.first(where: { $0.id == draft.id }), existing != draft {
                if existing.enabled && !draft.enabled {
                    let disabled = draft
                    RemoteMounts.shared.release(existing, then: {
                        self.save(disabled)
                        self.saved = disabled
                        self.error = nil
                    })
                    return
                }
                if let issue = RemoteMounts.shared.editIssue(existing) { throw FileProblem(issue) }
                if !RemoteTransfers.shared.activeTasks(in: draft.id).isEmpty {
                    throw FileProblem("请先在任务中心结束该映射的传输。")
                }
            }
            error = nil
            saved = draft
            save(draft)
        } catch { self.error = error.localizedDescription }
    }
}

private struct SFTPRootPicker: View {
    let connection: UUID
    let choose: (RemotePath) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var scope: RemotePath?
    @State private var entries: [RemoteDirectoryEntry] = []
    @State private var loaded: RemotePath?
    @State private var error: String?

    init(connection: UUID, initial: RemotePath?, choose: @escaping (RemotePath) -> Void) {
        self.connection = connection
        self.choose = choose
        _scope = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("选择服务器目录").font(.title2)
            HStack {
                Button("向上", systemImage: "arrow.up") { scope = scope?.parent() }.disabled(scope?.parent() == nil)
                Text(scope?.absolute ?? "登录目录").textSelection(.enabled)
            }
            if let error {
                Text(error).foregroundStyle(.secondary)
                Button("打开登录目录") { scope = nil }
            }
            List(entries.filter(\.attributes.directory)) { entry in
                Button { scope = entry.path } label: { Label(entry.name, systemImage: "folder") }
                    .buttonStyle(.plain)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("选择此目录") {
                    if let loaded { choose(loaded); dismiss() }
                }.keyboardShortcut(.defaultAction).disabled(loaded == nil)
            }
        }
        .task(id: scope) {
            entries = []
            loaded = nil
            error = nil
            do {
                let transport = try await RemoteSessions.shared.previewConnection(connection)
                let current = scope
                let result = try await Task.detached {
                    let flag = CancellationFlag()
                    let path = try current ?? transport.client.home(cancel: flag)
                    return (path, try transport.client.entries(in: path, cancel: flag))
                }.value
                guard !Task.isCancelled else { return }
                loaded = result.0
                entries = result.1
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .padding(20).frame(width: 520, height: 390)
    }
}
