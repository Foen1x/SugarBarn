import AppKit
import FileCore
import SwiftUI
import ServiceManagement

struct RemotePreferences: View {
    @Bindable private var library = Library.shared
    @State private var draft: SSHConnection?
    @State private var confirmingRemoval = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            Picker("远程位置设置", selection: $library.editingRemoteMaps) {
                Text("SSH 连接").tag(false)
                Text("目录映射").tag(true)
            }.pickerStyle(.segmented).frame(width: 245).padding(10)
            Divider()
            if library.editingRemoteMaps { RemoteMappingsPreferences() }
            else { connections }

            Divider()
            RemoteLoginLaunch().padding(.horizontal, 14).padding(.vertical, 8)
        }
    }

    private var connections: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                Text("SSH 连接").font(.headline)
                List(library.sshConnections, selection: $library.selectedSSHConnectionID) { connection in
                    Label(connection.name, systemImage: "network").tag(connection.id)
                }
                .onAppear { draft = library.sshConnections.first { $0.id == library.selectedSSHConnectionID } }
                .onChange(of: library.selectedSSHConnectionID) { _, id in
                    if let id { draft = library.sshConnections.first { $0.id == id } }
                }
                HStack {
                    Button("新建连接", systemImage: "plus") {
                        library.selectedSSHConnectionID = nil
                        draft = SSHConnection()
                    }.labelStyle(.iconOnly)
                    Button("移除连接", systemImage: "minus") { confirmingRemoval = true }
                        .labelStyle(.iconOnly).disabled(library.selectedSSHConnectionID == nil)
                    Spacer()
                }.buttonStyle(.borderless)
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            .padding(12).frame(minWidth: 160, idealWidth: 180)
            if let draft {
                SSHConnectionEditor(connection: draft, onSave: save).id(draft.id)
                    .frame(minWidth: 480)
            } else {
                ContentUnavailableView {
                    Label("SSH 连接", systemImage: "network")
                } description: {
                    Text("选择已有的连接，或新建连接供远程映射使用。")
                } actions: {
                    Button("新建连接") { draft = SSHConnection() }
                }
            }
        }
        .onChange(of: library.sshConnections) { _, connections in
            if let selection = library.selectedSSHConnectionID, !connections.contains(where: { $0.id == selection }) {
                library.selectedSSHConnectionID = nil
                draft = nil
            }
        }
        .confirmationDialog("移除这个连接？", isPresented: $confirmingRemoval) {
            Button("移除连接", role: .destructive, action: remove)
            Button("取消", role: .cancel) {}
        }
    }

    private func save(_ connection: SSHConnection) {
        if let index = library.sshConnections.firstIndex(where: { $0.id == connection.id }) {
            library.sshConnections[index] = connection
        } else {
            library.sshConnections.append(connection)
        }
        draft = connection
        library.selectedSSHConnectionID = connection.id
    }

    private func remove() {
        guard let id = library.selectedSSHConnectionID, let item = library.sshConnections.first(where: { $0.id == id }) else { return }
        if library.remoteMappings.contains(where: { $0.connectionID == id }) {
            error = "该连接仍用于目录映射，请先更换相关映射的连接。"
            return
        }
        do {
            try RemoteCredentials.shared.forget(item)
            let trust = RemoteAuthentication.trustDirectory(for: id)
            if FileManager.default.fileExists(atPath: trust.path) { try FileManager.default.removeItem(at: trust) }
            library.sshConnections.removeAll { $0.id == id }
            library.selectedSSHConnectionID = nil
            draft = nil
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct RemoteLoginLaunch: View {
    @State private var status = SMAppService.mainApp.status
    @State private var issue: String?

    var body: some View {
        HStack {
            Toggle("登录时打开 Macosplorer", isOn: Binding(get: {
                status == .enabled || status == .requiresApproval
            }, set: { enabled in
                do {
                    if enabled { try SMAppService.mainApp.register() }
                    else { try SMAppService.mainApp.unregister() }
                    issue = nil
                } catch { issue = error.localizedDescription }
                status = SMAppService.mainApp.status
            }))
            if status == .requiresApproval {
                Button("在系统设置中批准…") { SMAppService.openSystemSettingsLoginItems() }
            }
            Spacer()
            if let issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
        }
        .onAppear { status = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
    }
}

struct SSHConnectionEditor: View {
    private let onSave: ((SSHConnection) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SSHConnection
    @State private var password = ""
    @State private var remember: Bool
    @State private var testRoot = ""
    @State private var effective: SSHResolvedEndpoint?
    @State private var resolvedInput: [String]?
    @State private var result: RemoteProbeOutcome?
    @State private var cancellation = CancellationFlag()
    @State private var testing = false
    @State private var error: String?
    @State private var saved: SSHConnection?
    @State private var savedRemember: Bool?
    @State private var pendingApproval: SSHHostChallenge?

    init(connection: SSHConnection, testRoot: String = "", onSave: ((SSHConnection) -> Void)? = nil) {
        _draft = State(initialValue: connection)
        _remember = State(initialValue: connection.credentialID != nil)
        _testRoot = State(initialValue: testRoot)
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if onSave != nil {
                    connectionFields
                    authenticationFields
                }
                Section("测试连接") {
                    if onSave == nil {
                        LabeledContent("连接", value: draft.name)
                        if let effective { LabeledContent("实际连接", value: effective.label).textSelection(.enabled) }
                        LabeledContent("远程根目录", value: testRoot).textSelection(.enabled)
                    } else {
                        TextField("远程根目录（留空时测试登录目录）", text: $testRoot).accessibilityLabel("测试远程根目录")
                    }
                    if let result {
                        status("SSH 登录与 Shell", result.probe.login)
                        status("SFTP 浏览", result.probe.sftp)
                        status("指定根目录", result.probe.root)
                        if result.hostChanged {
                            Button("核对新主机指纹…") { startTest(reviewNewKey: true) }
                        }
                        if let challenge = result.challenge {
                            LabeledContent("主机", value: challenge.host).textSelection(.enabled)
                            LabeledContent("主机指纹", value: challenge.fingerprint).textSelection(.enabled)
                            Button("确认指纹…") { pendingApproval = challenge }
                        }
                    }
                }
                if onSave != nil {
                    Section("高级") {
                        Toggle("允许旧 SCP 仅传输已知路径", isOn: $draft.permitsLegacySCP)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(testing)
            Divider()
            HStack {
                if testing {
                    ProgressView().controlSize(.small)
                    Button("停止测试") { cancellation.cancel(); testing = false }
                } else if let error {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                } else if saved == draft, savedRemember == remember, password.isEmpty {
                    Text("已保存").foregroundStyle(.secondary)
                }
                Spacer()
                if onSave == nil { Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction) }
                Button("测试连接") { startTest() }.disabled(testing)
                if onSave != nil {
                    Button("保存连接", action: save).disabled(testing || resolvedInput != endpointInputID)
                }
            }.padding(12)
        }
        .task(id: endpointInputID) {
            if onSave == nil { startTest() }
            else { await refreshEffective() }
        }
        .onDisappear { cancellation.cancel() }
        .onChange(of: endpointInputID) { _, _ in result = nil }
        .onChange(of: testRoot) { _, _ in result = nil }
        .onChange(of: password) { _, _ in result = nil }
        .onChange(of: draft.authentication) { _, _ in password = "" }
        .confirmationDialog("信任这个 SSH 主机指纹？", isPresented: Binding(
            get: { pendingApproval != nil },
            set: { if !$0 { pendingApproval = nil } }
        ), presenting: pendingApproval) { challenge in
            Button("确认并重试") { startTest(approval: challenge) }
            Button("取消", role: .cancel) {}
        } message: { challenge in
            Text(challenge.host + "\n" + challenge.fingerprint)
        }
    }

    private var connectionFields: some View {
        Section("连接配置") {
            TextField("连接名称", text: $draft.name).accessibilityLabel("连接名称")
            Picker("来源", selection: $draft.source) {
                ForEach(SSHConnection.Source.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).accessibilityLabel("连接来源")
            if draft.source == .openSSH {
                TextField("SSH Host 别名", text: $draft.alias)
                    .accessibilityLabel("SSH Host 别名")
                    .help("使用当前用户的 OpenSSH 配置，包括密钥、端口及跳板。")
            } else {
                TextField("主机", text: $draft.host).accessibilityLabel("主机")
                TextField("账号", text: $draft.account).accessibilityLabel("账号")
                TextField("端口", value: $draft.port, format: .number.grouping(.never)).accessibilityLabel("端口")
            }
            if let effective {
                LabeledContent("实际连接", value: effective.label).textSelection(.enabled)
                if let jump = effective.proxyJump { LabeledContent("跳板", value: jump) }
            }
        }
    }

    private var authenticationFields: some View {
        Section("认证") {
            Picker("认证方式", selection: $draft.authentication) {
                ForEach(SSHConnection.Authentication.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).accessibilityLabel("认证方式")
            if draft.authentication == .key {
                LabeledContent("私钥") {
                    Button(draft.identityFile?.path ?? "选择…", action: chooseKey)
                        .lineLimit(1).truncationMode(.middle)
                }
                SecureField("私钥口令（可选，在本次运行中记住）", text: $password)
            }
            if draft.authentication == .password {
                SecureField(draft.credentialID == nil ? "密码" : "新密码（可选）", text: $password).accessibilityLabel("密码")
                Toggle("在系统钥匙串中记住密码", isOn: $remember)
            }
        }
    }

    private var endpointInputID: [String] {
        [draft.source.rawValue, draft.alias, draft.host, draft.account, String(draft.port),
         draft.authentication.rawValue, draft.identityFile?.path ?? ""]
    }

    private func status(_ title: String, _ capability: SSHProbe.Capability) -> some View {
        LabeledContent(title) {
            Label(capability.detail, systemImage: capability.available ? "checkmark.circle" : "exclamationmark.circle")
                .foregroundStyle(capability.available ? Color.primary : Color.secondary)
                .textSelection(.enabled)
        }
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.title = "选择 SSH 私钥"
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK { draft.identityFile = panel.url }
    }

    private func refreshEffective() async {
        effective = nil
        resolvedInput = nil
        let connection = draft
        let input = endpointInputID
        let flag = CancellationFlag()
        do {
            try await Task.sleep(for: .milliseconds(180))
            let endpoint = try await withTaskCancellationHandler {
                try await Task.detached {
                    try connection.normalized().resolve(cancel: flag)
                }.value
            } onCancel: { flag.cancel() }
            if !Task.isCancelled { effective = endpoint; resolvedInput = input }
        } catch {}
    }

    private func save() {
        do {
            guard let onSave, let effective, resolvedInput == endpointInputID else { return }
            var connection = try draft.normalized()
            if connection.authentication == .key, connection.identityFile == nil {
                throw FileProblem("请选择 SSH 私钥。")
            }
            for mapping in Library.shared.remoteMappings where mapping.connectionID == connection.id {
                if let issue = RemoteMounts.shared.editIssue(mapping) { throw FileProblem(issue) }
            }
            try RemoteCredentials.shared.save(password.isEmpty ? nil : password, for: &connection, endpoint: effective, remember: remember)
            draft = connection
            password = ""
            error = nil
            saved = connection
            savedRemember = remember
            onSave(connection)
            if let probe = result?.probe {
                RemoteSessions.shared.recordSuccessfulProbe(probe, configuration: connection)
            }
        } catch { self.error = error.localizedDescription }
    }

    private func startTest(reviewNewKey: Bool = false, approval: SSHHostChallenge? = nil) {
        do {
            let connection = try draft.normalized()
            let entered = connection.authentication != .automatic && !password.isEmpty ? password : nil
            if let entered, entered.contains(where: \.isNewline) { throw FileProblem("密码不能包含换行。") }
            let root = testRoot.isEmpty ? nil : try RemotePath(testRoot)
            cancellation.cancel()
            let flag = CancellationFlag()
            cancellation = flag
            result = nil
            error = nil
            testing = true
            Task {
                do {
                    let endpoint = try await Task.detached(priority: .userInitiated) {
                        try connection.resolve(cancel: flag)
                    }.value
                    let secret = try entered ?? RemoteCredentials.shared.passphrase(for: connection)
                        ?? RemoteCredentials.shared.password(for: connection, endpoint: endpoint)
                    let outcome = try await Task.detached(priority: .userInitiated) {
                        try RemoteAuthentication.probe(connection, endpoint: endpoint, root: root, password: secret, reviewNewKey: reviewNewKey,
                                                       approval: approval, cancel: flag)
                    }.value
                    if !flag.isCancelled {
                        result = outcome
                        effective = outcome.probe.endpoint
                        if entered == nil {
                            RemoteSessions.shared.recordSuccessfulProbe(outcome.probe, configuration: connection)
                        }
                    }
                } catch {
                    if !flag.isCancelled { self.error = error.localizedDescription }
                }
                if !flag.isCancelled { testing = false }
            }
        } catch { self.error = error.localizedDescription }
    }
}
