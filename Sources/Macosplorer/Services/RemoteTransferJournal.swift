import FileCore
import Foundation

struct RemoteFileTask: Identifiable, Codable, Sendable {
    enum Direction: String, Codable, Sendable { case upload, download }
    enum State: String, Codable, Sendable {
        case waiting = "等待", transferring = "传输中", published = "已提交，等待清理来源"
        case completed = "完成", skipped = "已跳过", interrupted = "传输中断", failed = "失败"
    }

    var id = UUID()
    let mappingID: UUID
    let connectionID: UUID
    let connectionPeer: SSHPeer
    let mappingRoot: RemotePath
    let direction: Direction
    let kind: TransferKind
    let local: LocationReference
    let localDirectory: FileIdentity
    let remote: RemotePath
    let scope: RemoteLocation
    var legacy: Bool? = nil
    var actionName: String? = nil
    var legacyDigest: String? = nil
    var state = State.waiting
    var reason: String?
    var bytes: UInt64 = 0
    var verification: SFTPFileTransfer.Verification?
    var directorySnapshot: SFTPDirectoryTransfer.Snapshot?
    var directoryVerification: SFTPDirectoryTransfer.Verification?
    var directoryStageToken: UUID?
    var directoryStagingIdentity: FileIdentity?
    var localSourceVersion: FileIdentity?
    var remoteSourceVersion: RemoteFileAttributes?
    var remoteDestination: RemotePath?
    var localDestination: URL?
    var didPublish = false

    var name: String { direction == .upload ? local.name : remote.name }
    var title: String { direction == .upload ? "上传" : "下载" }
    var temporaryName: String { ".macosplorer-transfer-" + id.uuidString }
    var needsWork: Bool { ![.completed, .skipped].contains(state) }
    var needsActionSourceCheck: Bool {
        guard actionName != nil, !didPublish else { return false }
        return direction == .upload ? localSourceVersion == nil : legacy != true && remoteSourceVersion == nil
    }
}

struct RemoteTransferJournal: Sendable {
    let file: URL

    init(file: URL = URL.applicationSupportDirectory.appending(path: "Macosplorer/RemoteTransfers.json")) {
        self.file = file
    }

    func load() throws -> [RemoteFileTask] {
        do {
            let data = try Data(contentsOf: file)
            return try JSONDecoder().decode([RemoteFileTask].self, from: data).map { item in
                guard item.state == .transferring else { return item }
                var item = item
                item.state = .interrupted
                item.reason = "上次传输已中断，可从任务中心重试。"
                return item
            }
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return []
        }
    }

    func save(_ items: [RemoteFileTask]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(items).write(to: file, options: .atomic)
    }
}
