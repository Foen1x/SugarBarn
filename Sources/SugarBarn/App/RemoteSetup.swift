import AppKit
import FileCore
import Observation

/// Owned only by the editor. The coordinator keeps a weak reference and
/// never copies the editor's fields or authentication input.
@MainActor
final class RemoteEditGuard {
    var dirty: () -> Bool = { false }
    var save: () -> Bool = { false }
    var busy: () -> Bool = { false }

    func mayLeave(confirm: (() -> NSApplication.ModalResponse)? = nil) -> Bool {
        if busy() { return false }
        guard dirty() else { return true }
        let alert = NSAlert()
        alert.messageText = "远程配置尚未保存"
        alert.addButton(withTitle: "继续编辑").keyEquivalent = "\r"
        alert.addButton(withTitle: "放弃更改").hasDestructiveAction = true
        alert.addButton(withTitle: "保存")
        switch confirm?() ?? alert.runModal() {
        case .alertSecondButtonReturn: return true
        case .alertThirdButtonReturn: return save()
        default: return false
        }
    }
}

struct RemoteSetupRequest: Identifiable, Sendable {
    let id = UUID()
    let tab: UUID
    let pane: UUID
    let navigation: Int
    let submission: Int
    let address: RemoteAddress?
    let matches: [UUID: SSHResolvedEndpoint]
    private let matchedConnections: [SSHConnection]
    var fromSidebar: Bool { address == nil }

    @MainActor init(_ browser: Browser, address: RemoteAddress? = nil, matches: [UUID: SSHResolvedEndpoint] = [:]) {
        tab = browser.tab.id
        pane = browser.pane.id
        navigation = browser.pane.scrollRequest
        submission = browser.addressGeneration
        self.address = address
        self.matches = matches
        matchedConnections = matches.isEmpty ? [] : browser.library.sshConnections.filter { matches[$0.id] != nil }
    }

    func matched(_ connection: SSHConnection) -> Bool {
        matchedConnections.contains(connection)
    }

    @MainActor func canOpen(_ mapping: RemoteMapping, in browser: Browser) -> Bool {
        current(in: browser) && browser.library.sshConnections.contains { $0.id == mapping.connectionID && matched($0) }
    }

    @MainActor func current(in browser: Browser) -> Bool {
        browser.tab.id == tab && browser.pane.id == pane && browser.pane.scrollRequest == navigation &&
            browser.addressGeneration == submission
    }

    var newConnection: SSHConnection {
        guard let address else { return SSHConnection() }
        if address.account == nil && address.port == nil {
            return SSHConnection(name: address.host, source: .openSSH, alias: address.host)
        }
        return SSHConnection(name: address.host, source: .direct, host: address.host,
                             port: address.port ?? 22, account: address.account ?? "")
    }

    static func nearest(_ mappings: [RemoteMapping], to path: RemotePath) -> [RemoteMapping] {
        let contained = mappings.filter { path.relative(to: $0.remoteRoot) != nil }
        guard let depth = contained.map({ $0.remoteRoot.components.count }).max() else { return mappings }
        return contained.filter { $0.remoteRoot.components.count == depth }
    }
}

/// Every path edit and picker selection supersedes the previous check, even
/// if the user later types the same path again.
struct RemoteRootCheck {
    private var pending: CancellationFlag?
    private(set) var readable: RemotePath?
    var checking: Bool { pending != nil }

    func verified(_ path: String) -> Bool {
        readable?.absolute.utf8.elementsEqual(path.utf8) == true
    }

    mutating func reset(selected: RemotePath? = nil) {
        pending?.cancel()
        pending = nil
        readable = selected
    }

    mutating func begin() -> CancellationFlag {
        reset()
        let flag = CancellationFlag()
        pending = flag
        return flag
    }

    mutating func finish(_ flag: CancellationFlag, directory: RemotePath?) -> Bool {
        guard pending === flag else { return false }
        pending = nil
        readable = directory
        return true
    }
}

struct RemoteSuggestion: Error {
    let request: RemoteSetupRequest
    let disabled: [RemoteMapping]
}

@MainActor @Observable
final class RemoteSetup {
    @ObservationIgnored weak var editor: RemoteEditGuard?
    @ObservationIgnored private weak var browser: Browser?
    private(set) var request: RemoteSetupRequest?
    private(set) var connection: SSHConnection?
    private(set) var mapping: RemoteMapping?
    private(set) var verifiedEndpoint: SSHResolvedEndpoint?
    private(set) var revision = UUID()

    @discardableResult
    func leave() -> Bool {
        guard editor?.mayLeave() != false else { return false }
        clear()
        return true
    }

    private func clear() {
        editor = nil
        request = nil
        connection = nil
        verifiedEndpoint = nil
        mapping = nil
        browser = nil
        revision = UUID()
    }

    func manage(mapping: UUID? = nil, connection: UUID? = nil) -> Bool {
        guard leave() else { return false }
        let library = Library.shared
        library.editingRemoteMaps = connection == nil
        if let connection { library.selectedSSHConnectionID = connection }
        else { library.selectedRemoteMapID = mapping }
        library.preferencesSection = .remote
        return true
    }

    func begin(_ request: RemoteSetupRequest, in browser: Browser) -> Bool {
        guard self.request?.id != request.id, leave() else { return false }
        self.browser = browser
        self.request = request
        let connections = browser.library.sshConnections
        let choices = request.fromSidebar ? connections : connections.filter(request.matched)
        if choices.isEmpty { connection = request.newConnection }
        else if choices.count == 1 { connection = choices[0] }
        browser.library.preferencesSection = .remote
        return true
    }

    func choose(_ next: SSHConnection?) {
        guard next != connection || mapping != nil, editor?.mayLeave() != false, request != nil else { return }
        editor = nil
        mapping = nil
        verifiedEndpoint = nil
        connection = next
    }

    @discardableResult
    func continueWith(_ saved: SSHConnection, endpoint: SSHResolvedEndpoint, home: RemotePath?, requestID: UUID) -> Bool {
        guard let request, request.id == requestID, mapping == nil, saved.id == connection?.id,
              Library.shared.sshConnections.contains(saved),
              let root = request.address?.path ?? home ?? (try? RemotePath("/")) else { return false }
        editor = nil
        verifiedEndpoint = endpoint
        connection = saved
        mapping = RemoteMapping(name: saved.name, connectionID: saved.id, remoteRoot: root)
        return true
    }

    func finish(_ saved: RemoteMapping, requestID: UUID, open: Bool = true,
                connect: @escaping @MainActor (RemoteMapping) async throws -> Void = {
                    _ = try await RemoteSessions.shared.connect($0, reason: .explicit)
                }) {
        guard let request, request.id == requestID, saved.id == mapping?.id, saved.connectionID == connection?.id,
              let connection, Library.shared.sshConnections.contains(connection),
              !Library.shared.remoteMappings.contains(where: { $0.id == saved.id }) else { return }
        Library.shared.remoteMappings.append(saved)
        Library.shared.selectedRemoteMapID = saved.id
        Library.shared.editingRemoteMaps = true
        let origin = browser
        clear()
        guard open, let origin else { return }
        let completedRevision = revision
        let wanted = request.address?.path
        let path = wanted.flatMap { $0.relative(to: saved.remoteRoot) != nil ? $0 : nil } ?? saved.remoteRoot
        Task {
            @MainActor func stillRelevant() -> Bool {
                revision == completedRevision && Library.shared.remoteMappings.contains(saved) &&
                    Library.shared.sshConnections.contains(connection)
            }
            var newTab = false
            @MainActor func confirmTarget() -> Bool {
                guard stillRelevant() else { return false }
                if newTab || request.current(in: origin) { return true }
                let prompt = NSAlert()
                prompt.messageText = "映射已保存，原窗格已经变化"
                prompt.addButton(withTitle: "仅保存")
                prompt.addButton(withTitle: "在新标签打开")
                newTab = prompt.runModal() == .alertSecondButtonReturn
                return newTab && stillRelevant()
            }
            while confirmTarget() {
                do {
                    try await connect(saved)
                    guard confirmTarget() else { return }
                    if newTab {
                        origin.openTab(at: Pane.HistoryLocation(remote: RemoteLocation(mappingID: saved.id, path: path)))
                    } else if path == saved.remoteRoot {
                        origin.openRemoteMapping(saved)
                    } else {
                        origin.openRemoteAddress(path, mapping: saved, paneID: request.pane, navigation: request.navigation)
                    }
                    FileBrowserRequests.shared.show(origin)
                    return
                } catch is CancellationError {
                    return
                } catch {
                    guard stillRelevant() else { return }
                    let alert = NSAlert()
                    alert.messageText = "映射已保留，连接未完成"
                    alert.informativeText = error.localizedDescription
                    for title in ["关闭", "重试连接", "编辑认证", "更换目录"] { alert.addButton(withTitle: title) }
                    let choice = alert.runModal()
                    guard stillRelevant() else { return }
                    switch choice {
                    case .alertSecondButtonReturn: continue
                    case .alertThirdButtonReturn: _ = manage(connection: saved.connectionID)
                    case NSApplication.ModalResponse(rawValue: 1003): _ = manage(mapping: saved.id)
                    default: break
                    }
                    return
                }
            }
        }
    }
}
