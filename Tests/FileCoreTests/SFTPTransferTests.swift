import FileCore
import Foundation
import XCTest

final class SFTPTransferTests: XCTestCase {
    func testLiveVerifiedUploadDownloadAndResume() throws {
        let service = try Fixture()
        let cancel = CancellationFlag()
        let server = try service.connection.connectSFTP(options: service.options, cancel: cancel)
        defer { server.close() }
        let home = try server.home(cancel: cancel)
        let suffix = UUID().uuidString
        let temporary = try home.appending(".transfer-" + suffix)
        let destination = try home.appending("北岸 file-" + suffix)
        defer {
            try? server.removeFile(temporary, cancel: cancel)
            try? server.removeFile(destination, cancel: cancel)
        }
        let local = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let source = local.appendingPathComponent("source.txt")
        let output = local.appendingPathComponent("output.txt")
        let data = Data((0..<77_392).map { UInt8(truncatingIfNeeded: $0 / 31) })
        try data.write(to: source)

        let partial = try server.open(temporary, mode: .createExclusive, cancel: cancel)
        try server.write(Data(data.prefix(14_000)), to: partial, offset: 0, cancel: cancel)
        try server.close(partial, cancel: cancel)
        let verified = try SFTPFileTransfer.upload(source, expected: FileIdentity(source), to: temporary, on: server,
                                                  allowResume: true, cancel: cancel)
        XCTAssertEqual(verified.resumedAt, 14_000)
        try server.publish(temporary, as: destination, replacing: false, cancel: cancel)
        let attributes = try server.attributes(of: destination, cancel: cancel)

        try Data(data.prefix(15_000)).write(to: output)
        let downloaded = try SFTPFileTransfer.download(destination, expected: attributes, to: output, from: server, allowResume: true, cancel: cancel)
        XCTAssertEqual(downloaded.resumedAt, 15_000)
        XCTAssertEqual(downloaded.sha256, verified.sha256)
        XCTAssertEqual(try Data(contentsOf: output), data)

        let wrong = try server.open(temporary, mode: .createExclusive, cancel: cancel)
        try server.write(Data("stale".utf8), to: wrong, offset: 0, cancel: cancel)
        try server.close(wrong, cancel: cancel)
        let restarted = try SFTPFileTransfer.upload(source, expected: FileIdentity(source), to: temporary, on: server,
                                                    allowResume: true, cancel: cancel)
        XCTAssertEqual(restarted.resumedAt, 0)
        XCTAssertEqual(restarted.sha256, verified.sha256)
    }

    func testLiveLegacySCPUsesKnownNonstandardPortAndQuotedPath() throws {
        let legacyPort = ProcessInfo.processInfo.environment["MACOSPLORER_LEGACY_SSH_FIXTURE_PORT"].flatMap(Int.init)
        let service = try Fixture(portOverride: legacyPort)
        var connection = service.connection
        connection.permitsLegacySCP = true
        let cancel = CancellationFlag()
        let local = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: local) }
        let output = local.appendingPathComponent("legacy.txt")
        let source = try RemotePath("/fixture-data/team docs/中文/known file.txt")
        if legacyPort != nil {
            let probe = try connection.probe(root: source.parent(), options: service.options, cancel: cancel)
            XCTAssertTrue(probe.login.available)
            XCTAssertFalse(probe.sftp.available)
            XCTAssertTrue(probe.sftp.detail.contains("无法列目录"), probe.sftp.detail)
            XCTAssertFalse(probe.root.available)
        }
        try connection.transferLegacySCP(local: output, remote: source, uploading: false, options: service.options, cancel: cancel)
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "fixture file\n")
    }

    private func fixtureDirectory() throws -> URL {
        try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
    }

    private struct Fixture {
        let connection: SSHConnection
        let options: SSHLaunchOptions

        init(portOverride: Int? = nil) throws {
            let values = ProcessInfo.processInfo.environment
            guard let port = portOverride ?? values["MACOSPLORER_SSH_FIXTURE_PORT"].flatMap(Int.init),
                  let folder = values["MACOSPLORER_SSH_FIXTURE_DIR"] else { throw XCTSkip("需要隔离 SSH 测试服务。") }
            let directory = URL(fileURLWithPath: folder)
            let hosts = directory.appendingPathComponent("known_hosts_\(port)")
            let serverKey = try String(contentsOf: directory.appendingPathComponent("host.pub"), encoding: .utf8)
            try Data(("[127.0.0.1]:\(port) " + serverKey).utf8).write(to: hosts)
            connection = SSHConnection(source: .direct, host: "127.0.0.1", port: port, account: "macprobe",
                                       authentication: .key, identityFile: directory.appendingPathComponent("client"))
            options = SSHLaunchOptions(knownHosts: hosts, resolvedEndpoint: try connection.resolve(cancel: CancellationFlag()))
        }
    }
}
