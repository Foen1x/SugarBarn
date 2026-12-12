import FileCore
import Foundation
import XCTest
@testable import Macosplorer

final class RemoteMappingTests: XCTestCase {
    func testLocalPairCreationDoesNotFollowASubstitutedSymlink() throws {
        let manager = FileManager.default
        let temporary = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: temporary) }
        let root = try FileOperations.create(in: temporary, name: "mapped", isDirectory: true)
        let elsewhere = try FileOperations.create(in: temporary, name: "outside", isDirectory: true)
        let expected = FileReference(root, follow: true)
        let paired = try FileOperations.createDirectories(below: expected, components: ["印刷 定稿", "第一批"])
        XCTAssertTrue(try FileIdentity(paired).directory)
        try manager.createSymbolicLink(at: root.appendingPathComponent("substitute"), withDestinationURL: elsewhere)
        XCTAssertThrowsError(try FileOperations.createDirectories(below: expected, components: ["substitute", "not-created"]))
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    func testPairingUsesDeepestCompletePathAndPreservesNames() throws {
        let manager = FileManager.default
        let base = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: base) }
        let root = try FileOperations.create(in: base, name: "北岸品牌", isDirectory: true)
        let nested = try FileOperations.create(in: root, name: "印刷", isDirectory: true)
        let sample = try FileOperations.create(in: nested, name: "第一 批", isDirectory: true)
        let sibling = try FileOperations.create(in: base, name: "北岸品牌-归档", isDirectory: true)
        let outer = RemoteMapping(name: "项目", connectionID: UUID(), remoteRoot: try RemotePath("/部署"),
                                  localRoot: LocationReference(root))
        let inner = RemoteMapping(name: "印刷", connectionID: UUID(), remoteRoot: try RemotePath("/印刷"),
                                  localRoot: LocationReference(nested))
        var tied = inner
        tied.id = UUID()
        XCTAssertEqual(RemoteMapping.deepestMatches([outer, inner, tied], containing: sample).map(\.id), [inner.id, tied.id])
        XCTAssertTrue(RemoteMapping.deepestMatches([outer, inner], containing: sibling).isEmpty)
        XCTAssertEqual(try inner.remotePath(for: sample)?.absolute, "/印刷/第一 批")
        XCTAssertEqual(inner.localPath(for: try RemotePath("/印刷/第一 批"))?.path, sample.path)
    }

    @MainActor
    func testSavedWorkspaceRestoresRemoteSubdirectoriesAsRemotePanes() throws {
        let mapping = UUID()
        let one = RemoteLocation(mappingID: mapping, path: try RemotePath("/project/一"))
        let two = RemoteLocation(mappingID: mapping, path: try RemotePath("/project/二"))
        let snapshot = WorkspaceSnapshot(tabs: [
            TabSnapshot(left: nil, right: nil, split: true, onRight: true, leftRemote: one, rightRemote: two),
            TabSnapshot(left: nil, right: nil, split: false, onRight: false, leftRemote: two)
        ], active: 0)
        let browser = Browser()
        browser.restoreWorkspace(try JSONDecoder().decode(WorkspaceSnapshot.self, from: JSONEncoder().encode(snapshot)))
        XCTAssertEqual(browser.tabs[0].left.remoteLocation, one)
        XCTAssertEqual(browser.pane.remoteLocation, two)
        XCTAssertEqual(browser.tabs[1].left.remoteLocation, two)
        XCTAssertNil(browser.pane.directory)
        XCTAssertFalse(browser.pane.isHome)
    }

    @MainActor
    func testRemoteRefreshTimesFollowThePaneAndDirectory() throws {
        let pane = Pane(location: nil, showHidden: false)
        let other = Pane(location: nil, showHidden: false)
        let mapping = UUID()
        let first = RemoteLocation(mappingID: mapping, path: try RemotePath("/one"))
        let second = RemoteLocation(mappingID: mapping, path: try RemotePath("/two"))
        let refreshed = Date(timeIntervalSince1970: 100)
        pane.navigate(remote: first)
        pane.showRemoteContents([], at: first, refreshed: refreshed)
        pane.navigate(remote: second)
        pane.showRemoteContents([], at: first, refreshed: refreshed.addingTimeInterval(100))
        XCTAssertNil(pane.remoteRefreshTimes[second])

        other.navigate(remote: first)
        XCTAssertNil(other.remoteRefreshTimes[first])
        pane.navigate(remote: first)
        XCTAssertEqual(pane.remoteRefreshTimes[first], refreshed)
    }

    @MainActor
    func testLiveWorkspaceUsesSSHHostAliasAndPausesOnChangedHostKey() async throws {
        let values = ProcessInfo.processInfo.environment
        guard let port = values["MACOSPLORER_SSH_FIXTURE_PORT"].flatMap(Int.init),
              let directory = values["MACOSPLORER_SSH_FIXTURE_DIR"],
              let helper = values["MACOSPLORER_SSH_HELPER"] else { throw XCTSkip("需要隔离 SSH 测试服务。") }
        let fixture = URL(fileURLWithPath: directory, isDirectory: true)
        let config = fixture.appendingPathComponent("alias-config-\(UUID())")
        defer { try? FileManager.default.removeItem(at: config) }
        let identity = fixture.appendingPathComponent("client")
        try Data("""
        Host studio-acceptance
            HostName 127.0.0.1
            Port \(port)
            User macprobe
            IdentityFile "\(identity.path)"
            IdentitiesOnly yes

        """.utf8).write(to: config, options: .withoutOverwriting)
        let connection = SSHConnection(source: .openSSH, alias: "studio-acceptance")
        let endpoint = try connection.resolve(configurationFile: config, cancel: CancellationFlag())
        XCTAssertEqual(endpoint.port, port)
        XCTAssertEqual(endpoint.account, "macprobe")
        XCTAssertTrue(endpoint.identityFiles.contains(identity.path))
        let trust = try RemoteAuthentication.trustFile(for: connection.id, endpoint: endpoint)
        try FileManager.default.createDirectory(at: trust.deletingLastPathComponent(), withIntermediateDirectories: true)
        let key = try String(contentsOf: fixture.appendingPathComponent("host.pub"), encoding: .utf8)
        let pinned = Data(("[127.0.0.1]:\(port) " + key).utf8)
        try pinned.write(to: trust)
        let workspace = UUID()
        let one = RemoteMapping(name: "交付", connectionID: connection.id, remoteRoot: try RemotePath("/fixture-data/team docs"),
                                trigger: .workspace, triggerWorkspaceID: workspace, readOnly: true)
        let two = RemoteMapping(name: "归档", connectionID: connection.id, remoteRoot: try RemotePath("/fixture-data"),
                                trigger: .workspace, triggerWorkspaceID: workspace)
        let library = Library.shared
        let savedConnections = library.sshConnections
        let savedMappings = library.remoteMappings
        let remote = RemoteSessions(askPassExecutable: URL(fileURLWithPath: helper), sshConfigurationFile: config)
        defer {
            remote.disconnect(one)
            remote.disconnect(two)
            library.sshConnections = savedConnections
            library.remoteMappings = savedMappings
            try? FileManager.default.removeItem(at: trust.deletingLastPathComponent())
        }
        library.sshConnections.append(connection)
        library.remoteMappings += [one, two]

        let firstLocation = RemoteLocation(mappingID: one.id, path: try one.remoteRoot.appending("中文"))
        let secondLocation = RemoteLocation(mappingID: two.id, path: two.remoteRoot)
        let browser = Browser()
        let snapshot = WorkspaceSnapshot(tabs: [firstLocation, secondLocation].map {
            TabSnapshot(left: nil, right: nil, split: false, onRight: false, leftRemote: $0)
        }, active: 0, namedID: workspace)
        browser.restoreWorkspace(try JSONDecoder().decode(WorkspaceSnapshot.self, from: JSONEncoder().encode(snapshot)))
        let transferIDs = RemoteTransfers.shared.items.map(\.id)
        remote.restoreWorkspace(browser.workspaceID)
        for _ in 0..<250 {
            if remote.status[one.id]?.online == true, remote.status[two.id]?.online == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(remote.status[one.id]?.online == true)
        XCTAssertTrue(remote.status[two.id]?.online == true)
        async let first = remote.connect(one, reason: .workspace)
        async let second = remote.connect(two, reason: .workspace)
        let pair = try await (first, second)
        XCTAssertTrue(pair.0.client === pair.1.client)
        XCTAssertTrue(remote.mountTransport(for: one)?.client === pair.0.client)
        XCTAssertTrue(remote.mountTransport(for: two)?.client === pair.1.client)
        XCTAssertGreaterThan(remote.revisions[one.id, default: 0], 0)
        XCTAssertEqual(browser.tabs.compactMap { $0.left.remoteLocation }, [firstLocation, secondLocation])
        let listed = try await remote.directory(firstLocation)
        XCTAssertEqual(listed.map(\.name), ["known file.txt"])
        XCTAssertThrowsError(try remote.verifyWriteAccess(one, transport: pair.0, revision: remote.revisions[one.id, default: 0]))
        XCTAssertEqual(RemoteTransfers.shared.items.map(\.id), transferIDs)

        remote.disconnect(one)
        XCTAssertNil(remote.mountTransport(for: one))
        XCTAssertTrue(remote.mountTransport(for: two)?.client === pair.1.client)
        remote.disconnect(two)
        let otherKey = try String(contentsOf: fixture.appendingPathComponent("client.pub"), encoding: .utf8)
        try Data(("[127.0.0.1]:\(port) " + otherKey).utf8).write(to: trust, options: .atomic)
        remote.restoreWorkspace(workspace)
        for _ in 0..<250 {
            if remote.status[one.id] == .changedIdentity, remote.status[two.id] == .changedIdentity { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(remote.status[one.id], .changedIdentity)
        XCTAssertEqual(remote.status[two.id], .changedIdentity)
        try pinned.write(to: trust, options: .atomic)
        do {
            _ = try await remote.connect(two, reason: .workspace)
            XCTFail("工作区恢复必须等待人工核对主机指纹")
        } catch {
            XCTAssertEqual(remote.status[two.id], .changedIdentity)
        }
        let verified = try await remote.connect(two, reason: .explicit)
        let recovered = try await remote.connect(one, reason: .workspace)
        XCTAssertTrue(recovered.client === verified.client)
        let previous = library.remoteMappings
        library.remoteMappings.removeAll { $0.id == one.id }
        remote.mappingsChanged(from: previous, to: library.remoteMappings)
        let remaining = try await remote.directory(secondLocation)
        XCTAssertTrue(remaining.contains { $0.name == "team docs" })
        let serverFiles = try await remote.directory(RemoteLocation(mappingID: two.id, path: firstLocation.path))
        XCTAssertEqual(serverFiles.map(\.name), ["known file.txt"])

        let previousConnections = library.sshConnections
        let connectionIndex = try XCTUnwrap(library.sshConnections.firstIndex(of: connection))
        let revision = remote.revisions[two.id, default: 0]
        library.sshConnections[connectionIndex].alias = "studio-edited"
        remote.connectionsChanged(from: previousConnections, to: library.sshConnections)
        XCTAssertNil(remote.endpoint(for: two))
        XCTAssertEqual(remote.status[two.id], .idle)
        XCTAssertGreaterThan(remote.revisions[two.id, default: 0], revision)
        XCTAssertThrowsError(try remote.verifyWriteAccess(two, transport: verified, revision: revision))
    }
}
