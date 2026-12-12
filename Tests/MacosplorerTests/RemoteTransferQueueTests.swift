import FileCore
import Foundation
import XCTest
@testable import Macosplorer

final class RemoteTransferQueueTests: XCTestCase {
    @MainActor
    func testLiveDirectoryDownloadResumesAnEmptyReservationAfterRelaunch() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["MACOSPLORER_SSH_FIXTURE_PORT"].flatMap(Int.init),
              let folder = env["MACOSPLORER_SSH_FIXTURE_DIR"],
              let helper = env["MACOSPLORER_SSH_HELPER"] else { throw XCTSkip("需要隔离 SSH 测试服务。") }
        let fixture = URL(fileURLWithPath: folder)
        let connection = SSHConnection(source: .direct, host: "127.0.0.1", port: port, account: "macprobe",
                                       authentication: .key, identityFile: fixture.appendingPathComponent("client"))
        let flag = CancellationFlag()
        let endpoint = try connection.resolve(cancel: flag)
        let trust = try RemoteAuthentication.trustFile(for: connection.id, endpoint: endpoint)
        try FileManager.default.createDirectory(at: trust.deletingLastPathComponent(), withIntermediateDirectories: true)
        let key = try String(contentsOf: fixture.appendingPathComponent("host.pub"), encoding: .utf8)
        try Data(("[127.0.0.1]:\(port) " + key).utf8).write(to: trust)
        let reference = try RemotePath("/fixture-data")
        let remote = try reference.appending("team docs")
        let mapping = RemoteMapping(name: "只读目录下载", connectionID: connection.id, remoteRoot: reference, readOnly: true)
        let local = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        let sessions = RemoteSessions(askPassExecutable: URL(fileURLWithPath: helper))
        let library = Library.shared
        library.sshConnections.append(connection)
        library.remoteMappings.append(mapping)
        defer {
            sessions.disconnect(mapping)
            library.sshConnections.removeAll { $0.id == connection.id }
            library.remoteMappings.removeAll { $0.id == mapping.id }
            try? FileManager.default.removeItem(at: trust.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: local)
        }
        let transport = try await sessions.connect(mapping, reason: .explicit)
        var saved = try RemoteFileTask(mappingID: mapping.id, connectionID: connection.id, connectionPeer: endpoint.peer,
                                      mappingRoot: reference, direction: .download, kind: .copy, local: LocationReference(local),
                                      localDirectory: FileIdentity(local, follow: true), remote: remote,
                                      scope: RemoteLocation(mappingID: mapping.id, path: reference),
                                      remoteSourceVersion: transport.client.attributes(of: remote, cancel: flag))
        let token = UUID()
        saved.directoryStageToken = token
        saved.state = .transferring
        let stage = local.appendingPathComponent(saved.temporaryName + "-" + token.uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let journal = RemoteTransferJournal(file: local.appendingPathComponent("directory-journal.json"))
        try journal.save([saved])
        let queue = RemoteTransfers(journal: journal, sessions: sessions)
        queue.retry(saved.id)
        let deadline = Date().addingTimeInterval(15)
        while queue.activeID != nil, Date() < deadline { try await Task.sleep(for: .milliseconds(35)) }
        let result = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(result.state, .completed, result.reason ?? "")
        XCTAssertTrue(result.verifiedForReuse)
        XCTAssertNil(try FileIdentity.existing(stage))
        let target = try XCTUnwrap(result.localDestination)
        let verification = try XCTUnwrap(result.directoryVerification)
        try SFTPDirectoryTransfer.verifyLocal(target, against: verification, cancel: flag)
        XCTAssertNotNil(verification.checksums["中文/known file.txt"])
        XCTAssertTrue(try transport.client.attributes(of: remote, cancel: flag).directory)
    }

    @MainActor
    func testLiveRetryFromJournalRestartsEditedSourceAndKeepsCompletedCopy() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["MACOSPLORER_SSH_FIXTURE_PORT"].flatMap(Int.init),
              let folder = env["MACOSPLORER_SSH_FIXTURE_DIR"],
              let helper = env["MACOSPLORER_SSH_HELPER"] else { throw XCTSkip("需要隔离 SSH 测试服务。") }
        let fixture = URL(fileURLWithPath: folder)
        let connection = SSHConnection(source: .direct, host: "127.0.0.1", port: port, account: "macprobe",
                                       authentication: .key, identityFile: fixture.appendingPathComponent("client"))
        let endpoint = try connection.resolve(cancel: CancellationFlag())
        let trust = try RemoteAuthentication.trustFile(for: connection.id, endpoint: endpoint)
        try FileManager.default.createDirectory(at: trust.deletingLastPathComponent(), withIntermediateDirectories: true)
        let key = try String(contentsOf: fixture.appendingPathComponent("host.pub"), encoding: .utf8)
        try Data(("[127.0.0.1]:\(port) " + key).utf8).write(to: trust)
        let reference = try RemotePath("/home/macprobe")
        let mapping = RemoteMapping(name: "传输回归", connectionID: connection.id, remoteRoot: reference, trigger: .manual)
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        let library = Library.shared
        let configured = library.sshConnections
        let mapped = library.remoteMappings
        let sessions = RemoteSessions(askPassExecutable: URL(fileURLWithPath: helper))
        defer {
            sessions.disconnect(mapping)
            library.sshConnections = configured
            library.remoteMappings = mapped
            try? FileManager.default.removeItem(at: trust.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: root)
        }
        library.sshConnections.append(connection)
        library.remoteMappings.append(mapping)
        let transport = try await sessions.connect(mapping, reason: .explicit)
        let flag = CancellationFlag()
        let scope = RemoteLocation(mappingID: mapping.id, path: reference)
        let first = root.appendingPathComponent(UUID().uuidString + ".txt")
        let second = root.appendingPathComponent(UUID().uuidString + ".txt")
        try Data("first completed content".utf8).write(to: first)
        try Data("previous content".utf8).write(to: second)
        func task(_ file: URL) throws -> RemoteFileTask {
            try RemoteFileTask(mappingID: mapping.id, connectionID: connection.id, connectionPeer: endpoint.peer,
                mappingRoot: reference, direction: .upload, kind: .copy, local: LocationReference(file),
                localDirectory: FileIdentity(root, follow: true), remote: reference.appending(file.lastPathComponent),
                scope: scope, localSourceVersion: FileIdentity(file))
        }
        var one = try task(first)
        var two = try task(second)
        let oldDestination = one.remote
        let newDestination = two.remote
        let stage = try reference.appending(two.temporaryName)
        defer {
            try? transport.client.removeFile(oldDestination, cancel: flag)
            try? transport.client.removeFile(newDestination, cancel: flag)
            try? transport.client.removeFile(stage, cancel: flag)
        }
        let original = try transport.client.open(oldDestination, mode: .createExclusive, cancel: flag)
        try transport.client.write(Data("already verified".utf8), to: original, offset: 0, cancel: flag)
        try transport.client.close(original, cancel: flag)
        let incomplete = try transport.client.open(stage, mode: .createExclusive, cancel: flag)
        try transport.client.write(Data("previous".utf8), to: incomplete, offset: 0, cancel: flag)
        try transport.client.close(incomplete, cancel: flag)
        one.state = .completed
        two.state = .transferring
        let journal = RemoteTransferJournal(file: root.appendingPathComponent("test.json"))
        try journal.save([one, two])
        try Data("edited after interruption".utf8).write(to: second)

        let queue = RemoteTransfers(journal: journal, sessions: sessions)
        XCTAssertEqual(queue.items.map(\.state), [.completed, .interrupted])
        queue.retry(two.id)
        let deadline = Date().addingTimeInterval(15)
        while queue.activeID != nil, Date() < deadline { try await Task.sleep(for: .milliseconds(35)) }
        let final = try XCTUnwrap(queue.items.first { $0.id == two.id })
        XCTAssertEqual(final.state, .completed, final.reason ?? "")
        XCTAssertEqual(final.verification?.resumedAt, 0)
        let newHash = try SFTPFileTransfer.digest(newDestination, on: transport.client, count: 25, cancel: flag)
        XCTAssertEqual(newHash, final.verification?.sha256)
        let firstHandle = try transport.client.open(oldDestination, mode: .read, cancel: flag)
        XCTAssertEqual(try transport.client.read(firstHandle, offset: 0, count: 64, cancel: flag), Data("already verified".utf8))
        try transport.client.close(firstHandle, cancel: flag)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }
}
