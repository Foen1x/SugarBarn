import FileCore
import Foundation
import XCTest
@testable import SugarBarn

final class RemoteAuthenticationTests: XCTestCase {
    func testLiveProbeApprovesSpecificHostThenAuthenticatesAndReadsRoot() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["MACOSPLORER_SSH_FIXTURE_PORT"].flatMap(Int.init),
              let folder = environment["MACOSPLORER_SSH_FIXTURE_DIR"],
              let helperPath = environment["MACOSPLORER_SSH_HELPER"] else { throw XCTSkip("需要隔离 SSH 测试服务。") }
        let connection = SSHConnection(source: .direct, host: "127.0.0.1", port: port, account: "macprobe", authentication: .password)
        let storage = RemoteAuthentication.trustDirectory(for: connection.id)
        defer { try? FileManager.default.removeItem(at: storage) }
        let root = try RemotePath("/fixture-data/team docs/中文")
        let flag = CancellationFlag()
        let endpoint = try connection.resolve(cancel: flag)
        let helper = URL(fileURLWithPath: helperPath)
        let password = try String(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("password"), encoding: .utf8)
            .trimmingCharacters(in: .newlines)
        let unknown = try RemoteAuthentication.probe(connection, endpoint: endpoint, root: root, password: password,
                                                     reviewNewKey: true, helper: helper, cancel: flag)
        XCTAssertFalse(unknown.probe.login.available)
        let fingerprint = try XCTUnwrap(unknown.challenge)
        let declined = try RemoteAuthentication.probe(connection, endpoint: endpoint, root: root, password: password,
                                                     reviewNewKey: true, helper: helper, cancel: flag)
        XCTAssertFalse(declined.probe.sftp.available)
        XCTAssertNotNil(declined.challenge)
        let approved = try RemoteAuthentication.probe(connection, endpoint: endpoint, root: root, password: password,
                                                      approval: fingerprint, helper: helper, cancel: flag)
        XCTAssertTrue(approved.probe.login.available, approved.probe.login.detail)
        XCTAssertTrue(approved.probe.sftp.available, approved.probe.sftp.detail)
        XCTAssertTrue(approved.probe.root.available, approved.probe.root.detail)
        let failed = try RemoteAuthentication.probe(connection, endpoint: endpoint, root: root, password: "invalid-fixture",
                                                    helper: helper, cancel: flag)
        XCTAssertFalse(failed.probe.sftp.available)
        XCTAssertNil(failed.challenge)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try RemoteAuthentication.trustFile(for: connection.id, endpoint: endpoint).path))
    }
}
