import FileCore
import Foundation

struct RemoteAction: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    let steps: [RemoteActionStep]

    init(name: String, completed tasks: [RemoteFileTask]) throws {
        self.name = name
        guard !tasks.isEmpty, tasks.allSatisfy(\.verifiedForReuse) else {
            throw FileProblem("只能保存已完成并核验内容的远程传输。")
        }
        steps = tasks.map(RemoteActionStep.init)
    }
}

struct RemoteActionStep: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let mappingID: UUID
    let connectionID: UUID
    let peer: SSHPeer
    let root: RemotePath
    let direction: RemoteFileTask.Direction
    let kind: TransferKind
    let local: LocationReference
    let localDirectory: FileIdentity
    let remote: RemotePath
    let scope: RemoteLocation
    let legacy: Bool?
    let verifiedDestination: String?

    init(_ item: RemoteFileTask) {
        id = item.id
        mappingID = item.mappingID
        connectionID = item.connectionID
        peer = item.connectionPeer
        root = item.mappingRoot
        direction = item.direction
        kind = item.kind
        local = item.local
        localDirectory = item.localDirectory
        remote = item.remote
        scope = item.scope
        legacy = item.legacy
        if item.direction == .upload, let path = item.remoteDestination, path != item.remote {
            verifiedDestination = path.absolute
        } else if item.direction == .download, let url = item.localDestination,
                  url.path != item.local.url.appendingPathComponent(item.remote.name).path {
            verifiedDestination = url.path
        } else {
            verifiedDestination = nil
        }
    }

    var operation: String {
        switch (direction, kind) {
        case (.upload, .copy): "上传副本"
        case (.download, .copy): "下载副本"
        case (.upload, .move): "移动到远程"
        case (.download, .move): "移动到本机"
        }
    }

    private var remoteLabel: String {
        let host = peer.host.contains(":") ? "[" + peer.host + "]" : peer.host
        return "\(peer.account)@\(host):\(peer.port) · \(remote.absolute)"
    }

    var source: String { direction == .upload ? local.url.path : remoteLabel }
    var destination: String {
        direction == .upload ? remoteLabel : local.url.appendingPathComponent(remote.name).path
    }

    func task() -> RemoteFileTask {
        RemoteFileTask(mappingID: mappingID, connectionID: connectionID, connectionPeer: peer,
            mappingRoot: root, direction: direction, kind: kind, local: local, localDirectory: localDirectory,
            remote: remote, scope: scope, legacy: legacy)
    }

    @MainActor
    func configurationIssue(in library: Library) -> String? {
        guard let mapping = library.remoteMappings.first(where: { $0.id == mappingID }), mapping.enabled else {
            return "映射已移除或停用。"
        }
        guard mapping.connectionID == connectionID, mapping.remoteRoot == root,
              scope.mappingID == mapping.id,
              let connection = library.sshConnections.first(where: { $0.id == connectionID }) else {
            return "连接或映射根已变更。"
        }
        if mapping.readOnly && (direction == .upload || kind == .move) { return "远程映射为只读。" }
        if legacy == true && !connection.permitsLegacySCP { return "此连接未启用旧 SCP。" }
        if let endpoint = RemoteSessions.shared.endpoint(for: mapping), endpoint.peer != peer { return "实际 SSH 端点已变化。" }
        return nil
    }
}

extension RemoteFileTask {
    var verifiedForReuse: Bool {
        actionName == nil && state == .completed &&
            (legacyDigest != nil || (didPublish && (verification != nil || directoryVerification != nil)))
    }
}

extension Library {
    func saveRemoteAction(_ action: RemoteAction) throws {
        var action = action
        action.name = action.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !action.name.isEmpty else { throw FileProblem("请输入动作名称。") }
        guard !remoteActions.contains(where: {
            $0.id != action.id && $0.name.localizedCaseInsensitiveCompare(action.name) == .orderedSame
        }) else { throw FileProblem("已有同名远程动作。") }
        if let index = remoteActions.firstIndex(where: { $0.id == action.id }) { remoteActions[index] = action }
        else { remoteActions.append(action) }
    }
}
