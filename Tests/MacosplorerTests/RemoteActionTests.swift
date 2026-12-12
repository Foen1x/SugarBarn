import FileCore
import Foundation
import XCTest
@testable import Macosplorer

final class RemoteActionTests: XCTestCase {
    @MainActor
    func testLiveVerifiedMoveReplaysAndReportsFailuresIndividually() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["MACOSPLORER_SSH_FIXTURE_PORT"].flatMap(Int.init),
              let folder = environment["MACOSPLORER_SSH_FIXTURE_DIR"],
              let helper = environment["MACOSPLORER_SSH_HELPER"] else { throw XCTSkip("需要隔离 SSH 测试服务。") }
        let fixture = URL(fileURLWithPath: folder)
        let connection = SSHConnection(source: .direct, host: "127.0.0.1", port: port, account: "macprobe",
                                       authentication: .key, identityFile: fixture.appendingPathComponent("client"))
        let endpoint = try connection.resolve(cancel: CancellationFlag())
        let trust = try RemoteAuthentication.trustFile(for: connection.id, endpoint: endpoint)
        try FileManager.default.createDirectory(at: trust.deletingLastPathComponent(), withIntermediateDirectories: true)
        let key = try String(contentsOf: fixture.appendingPathComponent("host.pub"), encoding: .utf8)
        try Data(("[127.0.0.1]:\(port) " + key).utf8).write(to: trust)
        let root = try RemotePath("/home/macprobe")
        let mapping = RemoteMapping(name: "动作验收", connectionID: connection.id, remoteRoot: root, trigger: .manual)
        let local = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        let library = Library.shared
        let sessions = RemoteSessions(askPassExecutable: URL(fileURLWithPath: helper))
        library.sshConnections.append(connection)
        library.remoteMappings.append(mapping)
        let name = UUID().uuidString
        defer {
            sessions.disconnect(mapping)
            library.remoteActions.removeAll { $0.name == name }
            library.remoteMappings.removeAll { $0.id == mapping.id }
            library.sshConnections.removeAll { $0.id == connection.id }
            try? FileManager.default.removeItem(at: trust.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: local)
        }

        let transport = try await sessions.connect(mapping, reason: .explicit)
        let file = try root.appending(name + "-download")
        let missing = try root.appending(name + "-missing")
        let upload = try root.appending(name + "-upload")
        let cancel = CancellationFlag()
        let payload = Data("verified move".utf8)
        func seedDownload(_ path: RemotePath) throws {
            let handle = try transport.client.open(path, mode: .createExclusive, cancel: cancel)
            try transport.client.write(payload, to: handle, offset: 0, cancel: cancel)
            try transport.client.close(handle, cancel: cancel)
        }

        let localUpload = local.appendingPathComponent(upload.name)
        func download(_ path: RemotePath) throws -> RemoteFileTask {
            try RemoteFileTask(mappingID: mapping.id, connectionID: connection.id, connectionPeer: endpoint.peer, mappingRoot: root,
                direction: .download, kind: .move, local: LocationReference(local), localDirectory: FileIdentity(local, follow: true),
                remote: path, scope: RemoteLocation(mappingID: mapping.id, path: root),
                remoteSourceVersion: SFTPFileTransfer.remoteAttributes(path, on: transport.client, cancel: cancel))
        }

        try seedDownload(file)
        defer {
            for path in [file, missing, upload] { try? transport.client.removeFile(path, cancel: cancel) }
        }
        let journal = RemoteTransferJournal(file: local.appendingPathComponent("queue.json"))
        let queue = RemoteTransfers(journal: journal, sessions: sessions)
        let manual = try download(file)
        XCTAssertThrowsError(try RemoteAction(name: name, completed: [manual]))
        try queue.add([manual])
        try await wait(for: queue)
        let downloaded = local.appendingPathComponent(file.name)
        let verified = try XCTUnwrap(queue.items.first)
        XCTAssertTrue(verified.verifiedForReuse, verified.reason ?? "")
        XCTAssertEqual(try Data(contentsOf: downloaded), payload)
        XCTAssertNil(try SFTPFileTransfer.remoteAttributes(file, on: transport.client, cancel: cancel))

        var missingStep = try download(missing)
        missingStep.state = .completed
        missingStep.didPublish = true
        missingStep.verification = verified.verification
        var changedStep = RemoteFileTask(mappingID: mapping.id, connectionID: connection.id, connectionPeer: endpoint.peer,
            mappingRoot: root, direction: .upload, kind: .move, local: LocationReference(localUpload),
            localDirectory: try FileIdentity(local, follow: true), remote: upload, scope: RemoteLocation(mappingID: mapping.id, path: root))
        changedStep.state = .completed
        changedStep.didPublish = true
        changedStep.verification = verified.verification

        let known = try RemoteAction(name: name, completed: [verified, missingStep, changedStep])
        let decoded = try JSONDecoder().decode(RemoteAction.self, from: JSONEncoder().encode(known))
        XCTAssertEqual(decoded, known)
        try library.saveRemoteAction(decoded)
        try FileManager.default.removeItem(at: downloaded)
        try seedDownload(file)
        try Data("previewed copy".utf8).write(to: localUpload)
        let prepared = await queue.prepareAction(decoded)
        XCTAssertEqual(prepared.map(\.state), [.waiting, .failed, .waiting])
        XCTAssertNotNil(prepared[0].remoteSourceVersion)
        XCTAssertNotNil(prepared[2].localSourceVersion)
        try FileManager.default.moveItem(at: localUpload, to: localUpload.appendingPathExtension("old"))
        let replacement = Data("replacement created after preview".utf8)
        try replacement.write(to: localUpload)
        try queue.addAction(decoded, prepared: prepared)
        try await wait(for: queue)
        let replay = try journal.load().filter { $0.actionName == name }
        XCTAssertEqual(replay.map(\.state), [.completed, .failed, .failed])
        XCTAssertTrue(replay[2].reason?.contains("替换") == true)
        XCTAssertNil(try SFTPFileTransfer.remoteAttributes(upload, on: transport.client, cancel: cancel))
        XCTAssertEqual(try Data(contentsOf: localUpload), replacement)
        XCTAssertEqual(try Data(contentsOf: downloaded), payload)
        XCTAssertNil(try SFTPFileTransfer.remoteAttributes(file, on: transport.client, cancel: cancel))

        let failedStep = try XCTUnwrap(queue.items.first { $0.id == replay[1].id })
        XCTAssertTrue(failedStep.needsActionSourceCheck)
        XCTAssertFalse(queue.retry(failedStep.id))
        try seedDownload(missing)
        let checked = try await queue.prepareRetry(failedStep)
        XCTAssertNotNil(checked.remoteSourceVersion)
        XCTAssertTrue(queue.retry(failedStep.id, checked: checked))
        try await wait(for: queue)
        XCTAssertEqual(queue.items.first { $0.id == failedStep.id }?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: local.appendingPathComponent(missing.name)), payload)
        XCTAssertNil(try SFTPFileTransfer.remoteAttributes(missing, on: transport.client, cancel: cancel))
        XCTAssertTrue(queue.retryIssue(replay[2])?.contains("替换") == true)

        try seedDownload(file)
        let unavailable = local.appendingPathComponent("old-download-location", isDirectory: true)
        let destination = local.appendingPathComponent("new-download-location", isDirectory: true)
        try FileManager.default.createDirectory(at: unavailable, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let copy = try RemoteFileTask(mappingID: mapping.id, connectionID: connection.id, connectionPeer: endpoint.peer, mappingRoot: root,
            direction: .download, kind: .copy, local: LocationReference(unavailable), localDirectory: FileIdentity(unavailable, follow: true),
            remote: file, scope: RemoteLocation(mappingID: mapping.id, path: root),
            remoteSourceVersion: SFTPFileTransfer.remoteAttributes(file, on: transport.client, cancel: cancel))
        try FileManager.default.removeItem(at: unavailable)
        try queue.add([copy])
        try await wait(for: queue)
        XCTAssertTrue(queue.canChooseNewDownloadDestination(copy))
        try await queue.retryDownload(copy, to: destination)
        try await wait(for: queue)
        XCTAssertEqual(queue.items.last?.state, .completed)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(file.name)), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unavailable.path))
        XCTAssertNotNil(try SFTPFileTransfer.remoteAttributes(file, on: transport.client, cancel: cancel))
    }

    @MainActor
    private func wait(for queue: RemoteTransfers) async throws {
        let deadline = Date().addingTimeInterval(12)
        while queue.activeID != nil {
            guard Date() < deadline else { throw FileProblem("远程动作超时。") }
            try await Task.sleep(for: .milliseconds(35))
        }
    }
}
