import FileCore
import SwiftUI

struct NetworkProxyPreferences: View {
    @Environment(\.appTheme) private var theme
    @State private var draft = AppNetworkProxy.settings
    @State private var port = String(AppNetworkProxy.settings.port)
    @State private var password = ""
    @State private var result: String?
    @State private var failed = false
    @State private var testing = false

    var body: some View {
        Form {
            Section("应用代理") {
                VStack(alignment: .leading, spacing: 7) {
                    Toggle("启用代理", isOn: $draft.enabled)
                    PreferencesSeparator()
                    Group {
                        LabeledContent("协议") {
                            Picker("协议", selection: $draft.kind) {
                                ForEach(NetworkProxySettings.Kind.allCases) { Text($0.rawValue).tag($0) }
                            }
                            .labelsHidden()
                        }
                        PreferencesSeparator()
                        LabeledContent("地址") {
                            TextField("地址", text: $draft.host, prompt: Text("主机名或 IP 地址"))
                                .labelsHidden()
                        }
                        PreferencesSeparator()
                        LabeledContent("端口") {
                            TextField("端口", text: $port, prompt: Text("8080"))
                                .labelsHidden()
                        }
                        PreferencesSeparator()
                        LabeledContent("用户名") {
                            TextField("用户名", text: $draft.username, prompt: Text("可选"))
                                .labelsHidden()
                        }
                        PreferencesSeparator()
                        LabeledContent("密码") {
                            SecureField("密码", text: $password, prompt: Text("留空保留已保存的密码"))
                                .labelsHidden()
                        }
                    }
                    .disabled(!draft.enabled || testing)
                    PreferencesSeparator()
                    HStack {
                        Button("测试连接", action: test).settingsShortcut(.testProxy).disabled(!draft.enabled || testing)
                        if testing { ProgressView().controlSize(.small) }
                        Spacer()
                        Button("保存", action: save).settingsShortcut(.saveProxy).buttonStyle(AppButtonStyle.prominent).disabled(testing)
                    }
                    if let result {
                        Text(result).foregroundStyle(failed ? Color.red : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Section {
                Text("保存后，主题下载和新建 SSH、SFTP、SCP、SSHFS 连接使用此代理。已打开的终端和已挂载的卷在重新连接后应用。访达和 SMB 系统卷使用 macOS 的网络设置。")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(theme == .standard ? .automatic : .hidden)
        .background(theme.windowColor)
    }

    private func validated() throws -> NetworkProxySettings {
        if !draft.enabled {
            var previous = AppNetworkProxy.settings
            previous.enabled = false
            return previous
        }
        guard let number = Int(port.trimmingCharacters(in: .whitespaces)), (1...65535).contains(number) else {
            throw FileProblem("请输入 1 到 65535 的端口。")
        }
        var settings = draft
        settings.port = number
        settings.host = settings.host.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.username = settings.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return settings
    }

    private func save() {
        do {
            let settings = try validated()
            try AppNetworkProxy.save(settings, enteredPassword: settings.enabled ? password : "")
            draft = settings
            port = String(settings.port)
            password = ""
            failed = false
            result = "代理设置已保存。"
        } catch {
            failed = true
            result = error.localizedDescription
        }
    }

    private func test() {
        do {
            let settings = try validated()
            let enteredPassword = password
            testing = true
            result = nil
            Task {
                defer { testing = false }
                do {
                    try await AppNetworkProxy.test(settings, enteredPassword: enteredPassword)
                    failed = false
                    result = "已通过代理连接 GitHub。"
                } catch {
                    failed = true
                    result = error.localizedDescription
                }
            }
        } catch {
            failed = true
            result = error.localizedDescription
        }
    }
}
