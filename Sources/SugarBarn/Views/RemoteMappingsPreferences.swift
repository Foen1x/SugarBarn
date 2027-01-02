import AppKit
import FileCore
import SwiftUI

struct RemoteMappingsPreferences: View {
    @Bindable private var library = Library.shared
    @State private var editing: RemoteMapping?
    @State private var removing = false

    var body: some View {
        HSplitView {
            RemoteSettingsList("目录映射", createLabel: "新建映射", removeLabel: "移除映射",
                               canCreate: !library.sshConnections.isEmpty, canRemove: library.selectedRemoteMapID != nil,
                               shortcuts: (.addRemoteMapping, .removeRemoteMapping),
                               create: beginNew, remove: { removing = true }) {
                List(library.remoteMappings, selection: Binding(get: { library.selectedRemoteMapID }, set: { next in
                    if let next, next != library.selectedRemoteMapID, library.remoteSetup.editor?.mayLeave() != false {
                        library.selectedRemoteMapID = next
                    }
                })) { mapping in
                    RemoteSettingsRow(title: mapping.name, subtitle: mapping.remoteRoot.absolute,
                                      icon: mapping.enabled ? "folder" : "folder.badge.minus").tag(mapping.id)
                }
                .listStyle(.sidebar).scrollContentBackground(.hidden)
                .overlay(alignment: .topLeading) {
                    if library.remoteMappings.isEmpty {
                        Text("暂无目录映射").font(.callout).foregroundStyle(.secondary)
                            .padding(.horizontal, 14).padding(.top, 12)
                            .allowsHitTesting(false)
                    }
                }
            }
            if let editing {
                VStack(spacing: 0) {
                    RemoteSettingsHeading(title: editing.name.isEmpty ? "新建目录映射" : editing.name, icon: "folder.badge.gearshape")
                    RemoteMappingEditor(mapping: editing, save: save, duplicate: duplicate).id(editing.id)
                }
                .frame(minWidth: 430, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ContentUnavailableView {
                    Label("目录映射", systemImage: "folder.badge.gearshape")
                } description: {
                    Text(library.sshConnections.isEmpty ? "请先保存一份 SSH 连接。" : "选择一个映射或新建映射。")
                } actions: {
                    if library.sshConnections.isEmpty {
                        Button("前往 SSH 连接", systemImage: "arrow.right") { library.editingRemoteMaps = false }
                            .buttonStyle(AppButtonStyle.prominent)
                    } else {
                        Button("新建映射", systemImage: "plus", action: beginNew).buttonStyle(AppButtonStyle.prominent)
                    }
                }
                .frame(minWidth: 430, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            if let id = library.selectedRemoteMapID { select(id) }
            else if editing == nil {
                library.selectedRemoteMapID = library.remoteMappings.first?.id
                select(library.selectedRemoteMapID)
            }
        }
        .onChange(of: library.selectedRemoteMapID) { _, id in if let id { select(id) } }
        .confirmationDialog("移除此目录映射？", isPresented: $removing, presenting: editing) { mapping in
            Button("移除映射", role: .destructive) {
                guard library.remoteSetup.editor?.mayLeave() != false,
                      let mapping = library.remoteMappings.first(where: { $0.id == mapping.id }) else { return }
                RemoteMounts.shared.release(mapping, then: {
                    library.remoteMappings.removeAll { $0 == mapping }
                    if library.selectedRemoteMapID == mapping.id {
                        library.selectedRemoteMapID = library.remoteMappings.first?.id
                        select(library.selectedRemoteMapID)
                    }
                })
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("服务器上的文件与共享的 SSH 连接会保留。")
        }
    }

    private func select(_ id: UUID?) {
        editing = library.remoteMappings.first { $0.id == id }
    }

    private func beginNew() {
        guard library.remoteSetup.editor?.mayLeave() != false, let connection = library.sshConnections.first, let root = try? RemotePath("/") else { return }
        library.selectedRemoteMapID = nil
        editing = RemoteMapping(name: "", connectionID: connection.id, remoteRoot: root)
    }

    private func duplicate(_ mapping: RemoteMapping) {
        guard library.remoteSetup.editor?.mayLeave() != false else { return }
        var next = library.remoteMappings.first { $0.id == mapping.id } ?? mapping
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

struct RemoteMappingEditor: View {
    private let verified: SSHResolvedEndpoint?
    @State private var baseline: RemoteMapping
    @State private var original: RemoteMapping?
    @State private var editGuard = RemoteEditGuard()
    @State private var rootCheck = RemoteRootCheck()
    @State private var advanced = false
    @State private var committed = false
    @Environment(\.appTheme) private var theme
    @Bindable private var library = Library.shared
    @State private var draft: RemoteMapping
    @State private var path: String
    @State private var pasted = ""
    @State private var browsing = false
    @State private var startAtHome = false
    @State private var testingConnection: SSHConnection?
    @State private var error: String?
    @State private var saved: RemoteMapping?
    @State private var previousMount: RemoteMountConfiguration?
    @State private var prefillTask: Task<Void, Never>?
    let save: (RemoteMapping) -> Void
    let duplicate: (RemoteMapping) -> Void

    init(mapping: RemoteMapping, verified: SSHResolvedEndpoint? = nil, save: @escaping (RemoteMapping) -> Void, duplicate: @escaping (RemoteMapping) -> Void) {
        self.verified = verified
        _baseline = State(initialValue: mapping)
        _original = State(initialValue: Library.shared.remoteMappings.first { $0.id == mapping.id })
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
                    if let verified {
                        LabeledContent("连接", value: verified.label)
                        Toggle("以只读方式打开", isOn: $draft.readOnly)
                            .toggleStyle(.checkbox).accessibilityLabel("以只读方式打开")
                    } else {
                        Picker("连接", selection: $draft.connectionID) {
                            ForEach(library.sshConnections) { Text($0.name).tag($0.id) }
                        }
                        HStack {
                            TextField("SFTP 或 SCP 地址", text: $pasted).accessibilityLabel("SFTP 或 SCP 地址")
                            Button("填入", action: prefill).settingsShortcut(.fillRemoteAddress).disabled(pasted.isEmpty)
                        }
                    }
                    HStack {
                        TextField("远程根目录", text: Binding(get: { path }, set: { value in
                            guard !value.utf8.elementsEqual(path.utf8) else { return }
                            rootCheck.reset()
                            path = value
                            error = nil
                        })).accessibilityLabel("远程根目录")
                        Button("浏览服务器…") { startAtHome = false; browsing = true }.settingsShortcut(.browseRemoteFolder).disabled(!library.sshConnections.contains { $0.id == draft.connectionID })
                    }
                    if verified != nil {
                        HStack {
                            Button("验证目录", action: checkRoot).disabled(rootCheck.checking)
                            if rootCheck.checking { ProgressView().controlSize(.small) }
                            if rootCheck.verified(path) { Text("目录可读") }
                            Button("选择登录目录…") { startAtHome = true; browsing = true }
                        }
                    }
                }
                if verified != nil { DisclosureGroup("高级", isExpanded: $advanced) { advancedOptions } }
                else { advancedOptions }
            }
            .formStyle(.grouped)
            .scrollContentBackground(theme == .standard ? .automatic : .hidden)
            .background(theme.windowColor)
            .disabled(committed || RemoteMounts.shared.releasing.contains(draft.id))
            PreferencesSeparator()
            actions
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: $browsing) {
            SFTPRootPicker(connection: draft.connectionID, initial: startAtHome ? nil : try? RemotePath(path), verified: verified) {
                path = $0.absolute
                rootCheck.reset(selected: $0)
                error = nil
            }
        }
        .sheet(item: $testingConnection) { connection in
            SSHConnectionEditor(connection: connection, testRoot: path).frame(minWidth: 500, minHeight: 300)
        }
        .onAppear {
            RemoteMounts.shared.refresh(library.remoteMappings)
            editGuard.busy = { RemoteMounts.shared.releasing.contains(draft.id) }
            editGuard.dirty = { draft != baseline || !baseline.remoteRoot.absolute.utf8.elementsEqual(path.utf8) || !pasted.isEmpty }
            editGuard.save = { commit(leaving: true) }
            library.remoteSetup.editor = editGuard
        }
        .onDisappear {
            prefillTask?.cancel()
            rootCheck.reset()
            editGuard.dirty = { false }
            editGuard.save = { false }
            editGuard.busy = { false }
            if library.remoteSetup.editor === editGuard { library.remoteSetup.editor = nil }
        }
    }

    @ViewBuilder private var advancedOptions: some View {
        Section("本机配对") {
            Button(draft.localRoot?.url.path ?? "选择本机目录…", action: chooseLocal).settingsShortcut(.choosePairedFolder)
            if draft.localRoot != nil { Button("清除本机配对") { draft.localRoot = nil }.settingsShortcut(.clearPairedFolder) }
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
            if verified == nil {
                Toggle("以只读方式打开", isOn: $draft.readOnly)
                Toggle("启用映射", isOn: $draft.enabled)
            }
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
                Button(draft.mount?.mountPoint?.path ?? "选择挂载点…", action: chooseMountPoint).settingsShortcut(.chooseMountPoint)
                if draft.mount?.mountPoint != nil { Button("使用应用默认挂载点") { draft.mount?.mountPoint = nil }.settingsShortcut(.resetMountPoint) }
            }
            if draft.mount != nil || current?.mount != nil {
                LabeledContent("挂载能力", value: mounts.provider.title)
                if let current, let url = mounts.verifiedLocation(current) {
                    LabeledContent("实际挂载路径", value: url.path).textSelection(.enabled)
                    Button("在访达中打开") { mounts.openInFinder(current) }.settingsShortcut(.openRemoteVolume)
                    Button("推出") { mounts.release(current) }.settingsShortcut(.ejectRemoteVolume)
                } else if let current, current.mount != nil {
                    let status = mounts.displayStatus(for: current)
                    let waiting = mounts.releasing.contains(current.id)
                    let savedConfiguration = current == draft && current.remoteRoot.absolute.utf8.elementsEqual(path.utf8)
                    Text(waiting ? "正在断开或推出" : status.label).font(.caption).foregroundStyle(.secondary)
                    if mounts.canEject(current) {
                        Button("推出") { mounts.release(current) }.settingsShortcut(.ejectRemoteVolume)
                    } else {
                        if !savedConfiguration {
                            Text("保存更改后可挂载。").font(.caption).foregroundStyle(.secondary)
                        }
                        Button("挂载") { mounts.mount(current) }.settingsShortcut(.mountRemoteVolume)
                            .disabled(!savedConfiguration || mounts.mountIssue(current) != nil)
                    }
                }
                if !mounts.provider.available {
                    Button("重新检查挂载组件") { mounts.refresh(library.remoteMappings) }.settingsShortcut(.refreshMountProvider)
                }
            }
        }
    }

    private var actions: some View {
        HStack {
            if let error { Text(error).foregroundStyle(.red) }
            else if saved == draft, saved?.remoteRoot.absolute.utf8.elementsEqual(path.utf8) == true { Text("已保存").foregroundStyle(.secondary) }
            Spacer()
            if library.remoteMappings.contains(where: { $0.id == draft.id }) {
                Button("复制配置") { duplicate(draft) }.settingsShortcut(.duplicateRemoteMapping)
            }
            if verified == nil {
                Button("测试连接…") {
                    testingConnection = library.sshConnections.first { $0.id == draft.connectionID }
                }.settingsShortcut(.testRemoteMapping)
                    .disabled((try? RemotePath(path)) == nil || !library.sshConnections.contains { $0.id == draft.connectionID })
            }
            Button(verified == nil ? "保存映射" : "保存并打开") { _ = commit() }.settingsShortcut(.saveRemoteMapping)
                .disabled(committed || rootCheck.checking || RemoteMounts.shared.releasing.contains(draft.id) || (verified != nil && !rootCheck.verified(path)))
                .buttonStyle(AppButtonStyle.prominent)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(theme.controlColor)
    }

    private func checkRoot() {
        let flag = rootCheck.begin()
        let requested = path
        error = nil
        Task {
            do {
                try flag.check()
                let root = try RemotePath(requested)
                let transport = try await RemoteSessions.shared.previewConnection(draft.connectionID)
                try flag.check()
                guard transport.endpoint == verified else { throw FileProblem("实际连接已变化，请返回重新测试。") }
                try await Task.detached { try transport.client.checkDirectory(root, cancel: flag) }.value
                if rootCheck.finish(flag, directory: root) { path = root.absolute }
            } catch {
                if rootCheck.finish(flag, directory: nil) { self.error = error.localizedDescription }
            }
        }
    }

    private func prefill() {
        do {
            let address = try RemoteAddress(pasted.trimmingCharacters(in: .whitespacesAndNewlines))
            let requestedText = pasted
            let existingSelection = draft.connectionID
            let connections = library.sshConnections
            let currentPath = path
            prefillTask?.cancel()
            let flag = CancellationFlag()
            prefillTask = Task {
                let matches = await withTaskCancellationHandler {
                    await Task.detached {
                        connections.filter { connection in
                            guard !flag.isCancelled, let endpoint = try? connection.resolve(cancel: flag) else { return false }
                            return address.matches(connection: connection, endpoint: endpoint)
                        }
                    }.value
                } onCancel: { flag.cancel() }
                guard !Task.isCancelled, requestedText.utf8.elementsEqual(pasted.utf8),
                      existingSelection == draft.connectionID, path.utf8.elementsEqual(currentPath.utf8) else { return }
                let currentMatches = matches.filter { library.sshConnections.contains($0) }
                let selected = currentMatches.count == 1 ? currentMatches.first : currentMatches.first(where: { $0.id == existingSelection })
                guard let selected else {
                    error = currentMatches.isEmpty ? "请先保存匹配该地址的 SSH 连接。" : "多个连接符合该地址。请选择要使用的连接，再填入。"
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

    private func commit(leaving: Bool = false) -> Bool {
        do {
            guard !committed, original == library.remoteMappings.first(where: { $0.id == draft.id }) else {
                throw FileProblem("映射已变更，请重新选择。")
            }
            if verified != nil {
                guard rootCheck.verified(path) else { throw FileProblem("请先验证目录。") }
                guard let saved = library.remoteSetup.connection, library.sshConnections.contains(saved),
                      saved.id == draft.connectionID else { throw FileProblem("连接已更改，请返回重新测试。") }
            }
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
                        guard library.remoteMappings.contains(existing) else { return }
                        baseline = disabled
                        original = disabled
                        pasted = ""
                        self.save(disabled)
                        self.saved = disabled
                        self.error = nil
                    })
                    return false
                }
                if let issue = RemoteMounts.shared.editIssue(existing) { throw FileProblem(issue) }
                if !RemoteTransfers.shared.activeTasks(in: draft.id).isEmpty {
                    throw FileProblem("请先在任务中心结束该映射的传输。")
                }
            }
            error = nil
            baseline = draft
            original = draft
            saved = draft
            path = draft.remoteRoot.absolute
            pasted = ""
            if verified != nil { committed = true }
            if leaving, verified != nil, let request = library.remoteSetup.request {
                library.remoteSetup.finish(draft, requestID: request.id, open: false)
            } else { save(draft) }
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
}

private struct SFTPRootPicker: View {
    let connection: UUID
    let verified: SSHResolvedEndpoint?
    let choose: (RemotePath) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var scope: RemotePath?
    @State private var entries: [RemoteDirectoryEntry] = []
    @State private var loaded: RemotePath?
    @State private var error: String?

    init(connection: UUID, initial: RemotePath?, verified: SSHResolvedEndpoint? = nil, choose: @escaping (RemotePath) -> Void) {
        self.verified = verified
        self.connection = connection
        self.choose = choose
        _scope = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("选择服务器目录").font(.title2)
            HStack {
                let current = scope ?? loaded
                Button("向上", systemImage: "arrow.up") { scope = current?.parent() }.disabled(current?.parent() == nil)
                Text(current?.absolute ?? "登录目录").textSelection(.enabled)
            }
            if let error {
                Text(error).foregroundStyle(.secondary)
                Button("打开登录目录") { scope = nil }
            }
            List(entries.filter(\.attributes.directory)) { entry in
                Button { scope = entry.path } label: { Label(entry.name, systemImage: "folder") }
                    .buttonStyle(AppButtonStyle.plain)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("选择此目录") {
                    if let loaded, scope == nil || loaded == scope { choose(loaded); dismiss() }
                }.keyboardShortcut(.defaultAction).disabled(loaded == nil || (scope != nil && loaded != scope))
            }
        }
        .task(id: scope) { [scope] in
            entries = []
            loaded = nil
            error = nil
            do {
                let transport = try await RemoteSessions.shared.previewConnection(connection)
                if let verified, verified != transport.endpoint { throw FileProblem("实际连接已变化，请返回重新测试。") }
                try Task.checkCancellation()
                let flag = CancellationFlag()
                let result = try await withTaskCancellationHandler {
                    try await Task.detached {
                        let path = try scope ?? transport.client.home(cancel: flag)
                        return (path, try transport.client.entries(in: path, cancel: flag))
                    }.value
                } onCancel: { flag.cancel() }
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
