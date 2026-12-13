import AppKit
import FileCore
import SwiftUI

struct RemotePreferences: View {
    @Bindable private var library = Library.shared
    @Environment(\.appTheme) private var theme
    @State private var draft: SSHConnection?
    @State private var confirmingRemoval = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                sectionButton("SSH 连接", icon: "server.rack", mappings: false)
                    .settingsShortcut(.showSSHConnections)
                sectionButton("目录映射", icon: "folder.badge.gearshape", mappings: true)
                    .settingsShortcut(.showRemoteMappings)
            }
            .padding(3)
            .background(theme.surfaceColor, in: RoundedRectangle(cornerRadius: 8))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(theme.controlColor)
            PreferencesSeparator()
            if library.editingRemoteMaps { RemoteMappingsPreferences() }
            else { connections }

        }
        .background(theme.surfaceColor)
    }

    private func sectionButton(_ title: String, icon: String, mappings: Bool) -> some View {
        let selected = library.editingRemoteMaps == mappings
        return Button { library.editingRemoteMaps = mappings } label: {
            Label(title, systemImage: icon)
                .font(.callout.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background(selected ? theme.selectionColor() : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(AppButtonStyle.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var connections: some View {
        HSplitView {
            RemoteSettingsList("SSH 连接", createLabel: "新建连接", removeLabel: "移除连接",
                               canRemove: library.selectedSSHConnectionID != nil,
                               shortcuts: (.addSSHConnection, .removeSSHConnection), create: beginNew, remove: { confirmingRemoval = true }) {
                List(library.sshConnections, selection: $library.selectedSSHConnectionID) { connection in
                    RemoteSettingsRow(title: connection.name,
                                      subtitle: connection.source == .openSSH ? connection.alias : connection.host,
                                      icon: "network").tag(connection.id)
                }
                .listStyle(.sidebar).scrollContentBackground(.hidden)
                .overlay(alignment: .topLeading) {
                    if library.sshConnections.isEmpty {
                        Text("暂无 SSH 连接").font(.callout).foregroundStyle(.secondary)
                            .padding(.horizontal, 14).padding(.top, 12)
                            .allowsHitTesting(false)
                    }
                }
            }
            if let draft {
                VStack(spacing: 0) {
                    RemoteSettingsHeading(title: draft.name.isEmpty ? "新建 SSH 连接" : draft.name, icon: "network")
                    SSHConnectionEditor(connection: draft, onSave: save).id(draft.id)
                }
                .frame(minWidth: 430, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ContentUnavailableView {
                    Label("SSH 连接", systemImage: "network")
                } description: {
                    Text("选择已有的连接，或新建连接供远程映射使用。")
                } actions: {
                    Button("新建连接", systemImage: "plus", action: beginNew).buttonStyle(AppButtonStyle.prominent)
                }
                .frame(minWidth: 430, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            if let id = library.selectedSSHConnectionID {
                if draft?.id != id { draft = library.sshConnections.first { $0.id == id } }
            } else if draft == nil {
                draft = library.sshConnections.first
                library.selectedSSHConnectionID = draft?.id
            }
        }
        .onChange(of: library.selectedSSHConnectionID) { _, id in
            if let id { draft = library.sshConnections.first { $0.id == id } }
        }
        .onChange(of: library.sshConnections) { _, connections in
            if let selection = library.selectedSSHConnectionID, !connections.contains(where: { $0.id == selection }) {
                library.selectedSSHConnectionID = nil
                draft = nil
            }
        }
        .confirmationDialog("移除这个连接？", isPresented: $confirmingRemoval, presenting: draft) { connection in
            Button("移除连接", role: .destructive) { remove(connection) }
            Button("取消", role: .cancel) {}
        }
        .alert("无法移除连接", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private func beginNew() {
        library.selectedSSHConnectionID = nil
        draft = SSHConnection()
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

    private func remove(_ item: SSHConnection) {
        let id = item.id
        guard library.sshConnections.contains(item) else {
            error = "连接已变更，请重新选择。"
            return
        }
        if library.remoteMappings.contains(where: { $0.connectionID == id }) {
            error = "该连接仍用于目录映射，请先更换相关映射的连接。"
            return
        }
        do {
            try RemoteCredentials.shared.forget(item)
            let trust = RemoteAuthentication.trustDirectory(for: id)
            if FileManager.default.fileExists(atPath: trust.path) { try FileManager.default.removeItem(at: trust) }
            library.sshConnections.removeAll { $0.id == id }
            if library.selectedSSHConnectionID == id {
                draft = library.sshConnections.first
                library.selectedSSHConnectionID = draft?.id
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct RemoteSettingsList<Content: View>: View {
    @Environment(\.appTheme) private var theme
    let title: String
    let createLabel: String
    let removeLabel: String
    let canCreate: Bool
    let canRemove: Bool
    let shortcuts: (create: SettingsShortcut, remove: SettingsShortcut)
    let create: () -> Void
    let remove: () -> Void
    let content: Content

    init(_ title: String, createLabel: String, removeLabel: String, canCreate: Bool = true, canRemove: Bool,
         shortcuts: (create: SettingsShortcut, remove: SettingsShortcut), create: @escaping () -> Void,
         remove: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.title = title
        self.createLabel = createLabel
        self.removeLabel = removeLabel
        self.canCreate = canCreate
        self.canRemove = canRemove
        self.shortcuts = shortcuts
        self.create = create
        self.remove = remove
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button(createLabel, systemImage: "plus", action: create)
                    .settingsShortcut(shortcuts.create).disabled(!canCreate).help(createLabel)
                Button(removeLabel, systemImage: "trash", action: remove)
                    .settingsShortcut(shortcuts.remove).disabled(!canRemove).help(removeLabel)
            }
            .labelStyle(.iconOnly).buttonStyle(AppButtonStyle.borderless)
            .padding(.horizontal, 14).frame(height: 44)
            PreferencesSeparator()
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 185, idealWidth: 215, maxWidth: 255, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.sidebarBackground)
    }
}

struct RemoteSettingsRow: View {
    let title: String
    let subtitle: String
    let icon: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        } icon: { Image(systemName: icon) }
            .padding(.vertical, 3)
    }
}

struct RemoteSettingsHeading: View {
    @Environment(\.appTheme) private var theme
    let title: String
    let icon: String

    var body: some View {
        Label(title, systemImage: icon)
            .font(.title3.weight(.semibold)).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).frame(height: 44)
            .background(theme.windowColor)
            .overlay(alignment: .bottom) { PreferencesSeparator() }
            .accessibilityAddTraits(.isHeader)
    }
}

struct SSHConnectionEditor: View {
    @Environment(\.appTheme) private var theme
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
                            Button("核对新主机指纹…") { startTest(reviewNewKey: true) }.settingsShortcut(.reviewSSHHostKey)
                        }
                        if let challenge = result.challenge {
                            LabeledContent("主机", value: challenge.host).textSelection(.enabled)
                            LabeledContent("主机指纹", value: challenge.fingerprint).textSelection(.enabled)
                            Button("确认指纹…") { pendingApproval = challenge }.settingsShortcut(.confirmSSHHostKey)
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
            .scrollContentBackground(theme == .standard ? .automatic : .hidden)
            .background(theme.windowColor)
            .disabled(testing)
            PreferencesSeparator()
            HStack {
                if testing {
                    ProgressView().controlSize(.small)
                    Button("停止测试") { cancellation.cancel(); testing = false }.settingsShortcut(.stopSSHTest)
                } else if let error {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                } else if saved == draft, savedRemember == remember, password.isEmpty {
                    Text("已保存").foregroundStyle(.secondary)
                }
                Spacer()
                if onSave == nil { Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction) }
                Button("测试连接") { startTest() }.settingsShortcut(.testSSHConnection).disabled(testing)
                if onSave != nil {
                    Button("保存连接", action: save).settingsShortcut(.saveSSHConnection).disabled(testing || resolvedInput != endpointInputID)
                        .buttonStyle(AppButtonStyle.prominent)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(theme.controlColor)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
            }.pickerStyle(.menu).accessibilityLabel("连接来源")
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
            }.pickerStyle(.menu).accessibilityLabel("认证方式")
            if draft.authentication == .key {
                LabeledContent("私钥") {
                    Button(draft.identityFile?.path ?? "选择…", action: chooseKey)
                        .settingsShortcut(.chooseSSHKey)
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
