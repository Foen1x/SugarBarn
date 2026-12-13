import AppKit
import FileCore
import Network
import Observation

struct RemoteTransport: Sendable {
    let configuration: SSHConnection
    let endpoint: SSHResolvedEndpoint
    let client: SFTPClient
    let broker: SSHAskPassBroker
    let launchOptions: SSHLaunchOptions
}

@MainActor
@Observable
final class RemoteSessions {
    enum Status: Equatable {
        case idle, connecting, online(Date), disconnected(String), inaccessible(String), needsAuthentication, changedIdentity
        var label: String {
            switch self {
            case .idle: "未连接"
            case .connecting: "正在连接"
            case .online: "已连接"
            case .disconnected(let reason), .inaccessible(let reason): reason
            case .needsAuthentication: "需要认证"
            case .changedIdentity: "主机身份已变化"
            }
        }

        var online: Bool { if case .online = self { true } else { false } }
    }

    enum Trigger {
        case explicit, access, startup, workspace, resume, passive
    }

    static let shared = RemoteSessions()
    private let askPassExecutable: URL?
    private let sshConfigurationFile: URL?
    private(set) var status: [UUID: Status] = [:]
    private(set) var revisions: [UUID: Int] = [:]
    private var shellAvailability: [UUID: (SSHConnection, SSHPeer, SSHProbe.Capability)] = [:]
    @ObservationIgnored private var connectionIssues: [UUID: (SSHConnection, Status)] = [:]
    @ObservationIgnored private var transports: [UUID: RemoteTransport] = [:]
    @ObservationIgnored private var waiting: [UUID: Pending] = [:]
    @ObservationIgnored private var opening: [UUID: MappingAttempt] = [:]
    @ObservationIgnored private var active: [UUID: UUID] = [:]
    @ObservationIgnored private var reconnect: Set<UUID> = []
    @ObservationIgnored private var suspended: Set<UUID> = []
    @ObservationIgnored private var latestRoot: [UUID: RemotePath] = [:]
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var sleepObserver: NSObjectProtocol?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var networkReachable = true
    @ObservationIgnored private var retryAttempts: [UUID: Int] = [:]

    init(askPassExecutable: URL? = nil, sshConfigurationFile: URL? = nil) {
        self.askPassExecutable = askPassExecutable
        self.sshConfigurationFile = sshConfigurationFile
    }

    private struct Pending {
        let id: UUID
        let configuration: SSHConnection
        let cancel: CancellationFlag
        let task: Task<RemoteTransport, Error>
    }

    private struct MappingAttempt {
        let id: UUID
        let mapping: RemoteMapping
        let task: Task<RemoteTransport, Error>
    }

    func start() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(online) }
        }
        monitor.start(queue: DispatchQueue(label: "com.macosplorer.remote-network"))
        let notifications = NSWorkspace.shared.notificationCenter
        sleepObserver = notifications.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.networkChanged(false) }
        }
        wakeObserver = notifications.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.networkChanged(true) }
        }
        for mapping in Library.shared.remoteMappings where mapping.enabled && mapping.trigger == .startup {
            prepare(mapping, reason: .startup)
        }
    }

    func restoreWorkspace(_ id: UUID?) {
        guard let id else { return }
        for mapping in Library.shared.remoteMappings where mapping.enabled && mapping.trigger == .workspace && mapping.triggerWorkspaceID == id {
            prepare(mapping, reason: .workspace)
        }
    }

    func prepare(_ mapping: RemoteMapping, reason: Trigger) {
        Task { try? await connect(mapping, reason: reason) }
    }

    func connect(_ mapping: RemoteMapping, reason: Trigger) async throws -> RemoteTransport {
        guard mapping.enabled else { throw FileProblem("映射已停用。") }
        guard Library.shared.remoteMappings.contains(mapping) else { throw FileProblem("此目录映射已变更。") }
        guard let connection = Library.shared.sshConnections.first(where: { $0.id == mapping.connectionID }) else {
            throw FileProblem("找不到此映射的 SSH 连接配置。")
        }
        let old = status[mapping.id] ?? .idle
        if reason != .explicit, let blocked = connectionIssues[connection.id], blocked.0 == connection {
            status[mapping.id] = blocked.1
            throw FileProblem(blocked.1.label)
        }
        if active[mapping.id] == connection.id, let cached = transports[connection.id], cached.configuration == connection, cached.client.available {
            return cached
        }
        if let attempt = opening[mapping.id], attempt.mapping == mapping { return try await attempt.task.value }
        guard permits(mapping, reason: reason, existing: old) else {
            throw FileProblem(old == .idle ? "按此映射的连接设置，需要手动连接或等待指定的工作区。" : old.label)
        }
        guard networkReachable else {
            status[mapping.id] = .disconnected("等待网络")
            throw FileProblem("等待网络")
        }
        suspended.remove(mapping.id)
        status[mapping.id] = .connecting
        let generation = UUID()
        let task = Task<RemoteTransport, Error> {
            defer { if opening[mapping.id]?.id == generation { opening[mapping.id] = nil } }
            do {
                let session = try await sharedTransport(connection)
                try await Task.detached {
                    try session.client.checkDirectory(mapping.remoteRoot, cancel: CancellationFlag())
                }.value
                guard networkReachable, opening[mapping.id]?.id == generation, Library.shared.remoteMappings.contains(mapping),
                      Library.shared.sshConnections.contains(connection),
                      transports[connection.id]?.client === session.client, !suspended.contains(mapping.id) else { throw CancellationError() }
                active[mapping.id] = connection.id
                if mapping.trigger != .manual { reconnect.insert(mapping.id) }
                retryAttempts[mapping.id] = nil
                status[mapping.id] = .online(Date())
                revisions[mapping.id, default: 0] += 1
                if mapping.mount?.automatically == true { RemoteMounts.shared.mount(mapping, transport: session) }
                return session
            } catch {
                if opening[mapping.id]?.id == generation, networkReachable {
                    let failure: Status = error is CancellationError ? .idle : classified(error)
                    status[mapping.id] = failure
                    rememberConnectionIssue(failure, for: connection)
                }
                throw error
            }
        }
        opening[mapping.id] = MappingAttempt(id: generation, mapping: mapping, task: task)
        return try await task.value
    }

    func directory(_ location: RemoteLocation, reason: Trigger = .passive) async throws -> [RemoteDirectoryEntry] {
        guard let mapping = Library.shared.remoteMappings.first(where: { $0.id == location.mappingID }) else {
            throw FileProblem("此映射已移除。")
        }
        guard location.independent == true || location.path.relative(to: mapping.remoteRoot) != nil else {
            throw FileProblem("此地址位于映射根目录之外。")
        }
        let transport = try await connect(mapping, reason: reason)
        let revision = revisions[mapping.id, default: 0]
        do {
            // Let an outstanding reply drain before dropping a cancelled view result.
            let contents = try await Task.detached(priority: .userInitiated) {
                let cancel = CancellationFlag()
                if location.independent != true {
                    try Self.verifyRoot(of: location.path, mapping: mapping, transport: transport, cancel: cancel)
                }
                return try transport.client.entries(in: location.path, cancel: cancel)
            }.value
            try Task.checkCancellation()
            guard networkReachable, active[mapping.id] == mapping.connectionID, revisions[mapping.id] == revision,
                  transports[mapping.connectionID]?.client === transport.client, Library.shared.remoteMappings.contains(mapping),
                  Library.shared.sshConnections.contains(transport.configuration) else {
                throw CancellationError()
            }
            latestRoot[mapping.id] = location.path
            status[mapping.id] = .online(Date())
            return contents
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as SFTPStatus {
            throw error
        } catch let problem as RemoteMappingScopeError {
            throw problem
        } catch {
            transportFailed(transport, error: error)
            throw error
        }
    }

    func disconnect(_ mapping: RemoteMapping) {
        suspended.insert(mapping.id)
        reconnect.remove(mapping.id)
        status[mapping.id] = .disconnected("已断开")
        revisions[mapping.id, default: 0] += 1
        active[mapping.id] = nil
        opening.removeValue(forKey: mapping.id)?.task.cancel()
        if !active.values.contains(mapping.connectionID), !opening.values.contains(where: { $0.mapping.connectionID == mapping.connectionID }) {
            waiting.removeValue(forKey: mapping.connectionID)?.cancel.cancel()
            releaseTransport(mapping.connectionID)
        }
    }

    func mappingsChanged(from previous: [RemoteMapping], to current: [RemoteMapping]) {
        for mapping in previous where !current.contains(mapping) {
            RemoteTransfers.shared.cancelTasks(in: mapping.id)
            disconnect(mapping)
            suspended.remove(mapping.id)
            status[mapping.id] = nil
            latestRoot[mapping.id] = nil
        }
    }

    func proxyChanged() {
        let reconnecting = reconnect
        connectionsChanged(from: Library.shared.sshConnections, to: [])
        reconnect = reconnecting
        for id in reconnecting { scheduleReconnect(id) }
    }

    func connectionsChanged(from previous: [SSHConnection], to current: [SSHConnection]) {
        let changed = Set(previous.filter { !current.contains($0) }.map(\.id))
        guard !changed.isEmpty else { return }
        for id in changed {
            waiting.removeValue(forKey: id)?.cancel.cancel()
            releaseTransport(id)
            shellAvailability[id] = nil
            connectionIssues[id] = nil
        }
        for mapping in Library.shared.remoteMappings where changed.contains(mapping.connectionID) {
            let id = mapping.id
            opening.removeValue(forKey: id)?.task.cancel()
            active[id] = nil
            reconnect.remove(id)
            latestRoot[id] = nil
            retryAttempts[id] = nil
            status[id] = suspended.contains(id) ? .disconnected("已断开") : .idle
            revisions[id, default: 0] += 1
        }
    }

    func previewConnection(_ id: UUID) async throws -> RemoteTransport {
        guard let connection = Library.shared.sshConnections.first(where: { $0.id == id }) else {
            throw FileProblem("请选择已保存的 SSH 连接。")
        }
        return try await sharedTransport(connection)
    }

    func endpoint(for mapping: RemoteMapping) -> SSHResolvedEndpoint? {
        mountTransport(for: mapping)?.endpoint
    }

    func mountTransport(for mapping: RemoteMapping) -> RemoteTransport? {
        guard networkReachable, status[mapping.id]?.online == true,
              active[mapping.id] == mapping.connectionID,
              let transport = transports[mapping.connectionID], transport.client.available,
              Library.shared.sshConnections.contains(transport.configuration) else { return nil }
        return transport
    }

    func recordShellCapability(_ capability: SSHProbe.Capability, configuration: SSHConnection, peer: SSHPeer) {
        guard Library.shared.sshConnections.contains(configuration) else { return }
        shellAvailability[configuration.id] = (configuration, peer, capability)
    }

    func recordSuccessfulProbe(_ probe: SSHProbe, configuration: SSHConnection) {
        guard Library.shared.sshConnections.contains(configuration), probe.sftp.available || probe.login.available else { return }
        clearConnectionIssue(for: configuration)
        if !probe.login.available {
            recordShellCapability(probe.login, configuration: configuration, peer: probe.endpoint.peer)
        } else {
            shellAvailability[configuration.id] = nil
        }
    }

    private func rememberConnectionIssue(_ status: Status, for configuration: SSHConnection) {
        guard status == .changedIdentity || status == .needsAuthentication else { return }
        connectionIssues[configuration.id] = (configuration, status)
    }

    private func clearConnectionIssue(for connection: SSHConnection) {
        guard let issue = connectionIssues[connection.id], issue.0 == connection else { return }
        connectionIssues[connection.id] = nil
        for mapping in Library.shared.remoteMappings where mapping.connectionID == connection.id && status[mapping.id] == issue.1 {
            status[mapping.id] = .idle
        }
    }

    func shellCapability(for mapping: RemoteMapping) -> SSHProbe.Capability? {
        guard let record = shellAvailability[mapping.connectionID], Library.shared.sshConnections.contains(record.0),
              endpoint(for: mapping)?.peer == record.1 else { return nil }
        return record.2
    }

    func verifyWriteAccess(_ mapping: RemoteMapping, transport: RemoteTransport, revision: Int) throws {
        guard !mapping.readOnly, mapping.enabled, Library.shared.remoteMappings.contains(mapping),
              active[mapping.id] == mapping.connectionID, Library.shared.sshConnections.contains(transport.configuration),
              transports[mapping.connectionID]?.client === transport.client, revisions[mapping.id] == revision else {
            throw FileProblem("远程映射已变更、断开或转为只读。")
        }
    }

    private func sharedTransport(_ connection: SSHConnection) async throws -> RemoteTransport {
        if let cached = transports[connection.id], cached.configuration == connection, cached.client.available { return cached }
        if let pending = waiting[connection.id], pending.configuration == connection { return try await pending.task.value }
        waiting.removeValue(forKey: connection.id)?.cancel.cancel()
        releaseTransport(connection.id)
        let flag = CancellationFlag()
        let id = UUID()
        let helper = askPassExecutable
        let configurationFile = sshConfigurationFile
        let task = Task<RemoteTransport, Error> {
            defer { if waiting[connection.id]?.id == id { waiting[connection.id] = nil } }
            let endpoint = try await Task.detached { try connection.resolve(configurationFile: configurationFile, cancel: flag) }.value
            let password = try RemoteCredentials.shared.password(for: connection, endpoint: endpoint)
            let passphrase = RemoteCredentials.shared.passphrase(for: connection)
            let result = try await Task.detached {
                let broker = try SSHAskPassBroker(endpoint: endpoint, password: password,
                                                 keyPath: connection.identityFile?.path, keyPassphrase: passphrase)
                var options = try RemoteAuthentication.options(for: connection, endpoint: endpoint, broker: broker, helper: helper)
                options.configurationFile = configurationFile
                let client = try connection.connectSFTP(options: options, cancel: flag)
                return RemoteTransport(configuration: connection, endpoint: endpoint, client: client, broker: broker,
                                       launchOptions: options)
            }.value
            guard waiting[connection.id]?.id == id, Library.shared.sshConnections.contains(connection) else {
                throw CancellationError()
            }
            transports[connection.id] = result
            clearConnectionIssue(for: connection)
            return result
        }
        waiting[connection.id] = Pending(id: id, configuration: connection, cancel: flag, task: task)
        return try await task.value
    }

    private func permits(_ mapping: RemoteMapping, reason: Trigger, existing: Status) -> Bool {
        if reason != .explicit, existing == .changedIdentity || existing == .needsAuthentication { return false }
        switch reason {
        case .explicit: return true
        case .startup: return mapping.trigger == .startup
        case .workspace: return mapping.trigger == .workspace
        case .access: return mapping.trigger != .manual
        case .resume, .passive:
            if suspended.contains(mapping.id) { return false }
            if reason == .resume { return reconnect.contains(mapping.id) }
            return mapping.trigger == .onAccess || existing == .connecting
        }
    }

    func transportFailed(_ transport: RemoteTransport, error: Error) {
        let connectionID = transport.configuration.id
        guard transports[connectionID]?.client === transport.client else { return }
        releaseTransport(connectionID)
        let failure = classified(error)
        rememberConnectionIssue(failure, for: transport.configuration)
        for id in active.keys.filter({ active[$0] == connectionID }) {
            status[id] = failure
            active[id] = nil
            scheduleReconnect(id)
        }
    }

    private func releaseTransport(_ id: UUID) {
        if let transport = transports.removeValue(forKey: id) {
            Task.detached { transport.client.close() }
        }
    }

    private func networkChanged(_ reachable: Bool) {
        guard networkReachable != reachable else { return }
        networkReachable = reachable
        if reachable {
            for id in reconnect { scheduleReconnect(id) }
        } else {
            for pending in waiting.values { pending.cancel.cancel() }
            waiting.removeAll()
            for (id, pending) in opening {
                pending.task.cancel()
                status[id] = .disconnected("等待网络")
            }
            opening.removeAll()
            for id in Array(transports.keys) { releaseTransport(id) }
            for id in active.keys {
                status[id] = .disconnected("等待网络")
                revisions[id, default: 0] += 1
            }
            active.removeAll()
        }
    }

    nonisolated static func verifyRoot(of path: RemotePath, mapping: RemoteMapping, transport: RemoteTransport,
                                       cancel: CancellationFlag) throws {
        guard path.relative(to: mapping.remoteRoot) != nil else { throw RemoteMappingScopeError() }
        let root = try transport.client.canonical(mapping.remoteRoot, cancel: cancel)
        let resolved = try transport.client.canonical(path, cancel: cancel)
        guard resolved.relative(to: root) != nil else { throw RemoteMappingScopeError() }
    }

    private func scheduleReconnect(_ id: UUID) {
        guard networkReachable, reconnect.contains(id), !suspended.contains(id),
              let mapping = Library.shared.remoteMappings.first(where: { $0.id == id }), mapping.enabled else { return }
        if status[id] == .changedIdentity || status[id] == .needsAuthentication { return }
        let attempt = min(retryAttempts[id, default: 0], 5)
        retryAttempts[id] = attempt + 1
        Task {
            try? await Task.sleep(for: .seconds(1 << attempt))
            guard networkReachable, !suspended.contains(id), active[id] == nil,
                  status[id] != .changedIdentity, status[id] != .needsAuthentication else { return }
            do {
                _ = try await connect(mapping, reason: .resume)
            } catch {
                if attempt < 5 { scheduleReconnect(id) }
            }
        }
    }

    private func classified(_ error: Error) -> Status {
        if let status = error as? SFTPStatus, status.code == 2 || status.code == 3 {
            return .inaccessible(error.localizedDescription)
        }
        let detail = error.localizedDescription
        if detail.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") { return .changedIdentity }
        if detail.contains("Permission denied (") || detail.contains("Host key verification failed") { return .needsAuthentication }
        return .disconnected(detail)
    }
}

struct RemoteMappingScopeError: LocalizedError {
    var errorDescription: String? { "服务器上的实际路径位于映射根目录之外。" }
}
