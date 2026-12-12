import FileCore
import Foundation

struct RemoteTerminalSession: Sendable {
    let location: RemoteLocation
    let transport: RemoteTransport
    let arguments: [String]
    let environment: [String: String]
    var endpoint: SSHResolvedEndpoint { transport.endpoint }
}

extension Browser {
    func remoteTerminalCommand(at location: RemoteLocation, targeted: Bool = true) -> FileCommand {
        let mapping = library.remoteMappings.first { $0.id == location.mappingID }
        let issue: String?
        if mapping?.enabled != true { issue = "映射已移除或停用" }
        else if RemoteSessions.shared.status[location.mappingID]?.online != true { issue = "远程位置未连接" }
        else if let mapping, let shell = RemoteSessions.shared.shellCapability(for: mapping), !shell.available { issue = "服务器未开放交互 shell" }
        else { issue = nil }
        return FileCommand(title: "在此处打开 SSH 终端", icon: "terminal", hint: targeted ? "" : settings.terminalShortcut.rawValue,
                           key: "terminal", reason: issue, detail: location.path.absolute, selected: !targeted && moduleTerminalVisible) {
            self.revealRemoteTerminal(at: location, new: targeted)
        }
    }

    func revealRemoteTerminal(at location: RemoteLocation, new: Bool) {
        if !new, let session = terminalSessions.last(where: { session in
            guard let remote = session.remote, remote.location.mappingID == location.mappingID, !session.exited else { return false }
            return terminalMatchesMapping(remote)
        }) {
            selectTerminal(session)
        } else {
            openRemoteTerminal(at: location)
        }
    }

    private func terminalMatchesMapping(_ terminal: RemoteTerminalSession) -> Bool {
        guard let mapping = library.remoteMappings.first(where: { $0.id == terminal.location.mappingID && $0.enabled }),
              mapping.connectionID == terminal.transport.configuration.id,
              library.sshConnections.contains(terminal.transport.configuration) else { return false }
        return RemoteSessions.shared.endpoint(for: mapping)?.peer == terminal.endpoint.peer
    }

    func openRemoteTerminal(at location: RemoteLocation) {
        guard let mapping = library.remoteMappings.first(where: { $0.id == location.mappingID }) else { return }
        Task {
            do {
                let transport = try await RemoteSessions.shared.connect(mapping, reason: .access)
                let flag = CancellationFlag()
                let options = try RemoteAuthentication.options(for: transport.configuration, endpoint: transport.endpoint,
                                                               broker: transport.broker)
                let capability = try await Task.detached {
                    if location.independent != true {
                        try RemoteSessions.verifyRoot(of: location.path, mapping: mapping, transport: transport, cancel: flag)
                    }
                    return try transport.configuration.testShell(options: options, requirePTY: true, cancel: flag)
                }.value
                RemoteSessions.shared.recordShellCapability(capability, configuration: transport.configuration, peer: transport.endpoint.peer)
                guard capability.available else { throw FileProblem("服务器未开放交互 shell · " + capability.detail) }
                guard self.library.remoteMappings.contains(mapping),
                      RemoteSessions.shared.mountTransport(for: mapping)?.client === transport.client else {
                    throw FileProblem("映射已断开或 SSH 连接已更改。")
                }
                let command = try transport.configuration.terminalArguments(at: location.path, options: options)
                let context = RemoteTerminalSession(location: location, transport: transport, arguments: command,
                    environment: transport.configuration.launchEnvironment(options))
                let session = FileTerminal(remote: context)
                self.terminalSessions.append(session)
                self.selectTerminal(session)
            } catch { showError("无法打开 SSH 终端", error.localizedDescription) }
        }
    }

    func showTerminalLocation(_ terminal: FileTerminal) {
        if let remote = terminal.remote {
            guard terminalMatchesMapping(remote), let path = terminal.remoteDirectory,
                  let mapping = library.remoteMappings.first(where: { $0.id == remote.location.mappingID }) else {
                showError("无法定位远程终端目录", "请确认终端使用的 SSH 连接仍与映射一致。")
                return
            }
            navigateRemote(RemoteLocation(mappingID: remote.location.mappingID, path: path,
                independent: path.relative(to: mapping.remoteRoot) == nil ? true : nil), directly: true)
        } else {
            go(terminal.directory)
        }
    }
}
