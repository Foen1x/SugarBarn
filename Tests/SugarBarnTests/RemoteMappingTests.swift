import FileCore
import Foundation
import XCTest
@testable import SugarBarn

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

extension RemoteMappingTests {
    @MainActor
    func testAddFlowPreservesRequestUntilExplicitSaveAndDoesNotDuplicate() async throws {
        let library = Library.shared
        let old = (library.sshConnections, library.remoteMappings, library.preferencesSection,
                   library.editingRemoteMaps, library.selectedRemoteMapID)
        defer {
            (library.sshConnections, library.remoteMappings, library.preferencesSection,
             library.editingRemoteMaps, library.selectedRemoteMapID) = old
        }
        library.remoteMappings = []
        library.sshConnections = []
        let browser = Browser()
        let flow = RemoteSetup()
        let request = RemoteSetupRequest(browser, address: try RemoteAddress("sftp://user@example.invalid:2222/target"))
        XCTAssertTrue(flow.begin(request, in: browser))
        XCTAssertFalse(flow.begin(request, in: browser))
        let connection = try XCTUnwrap(flow.connection)
        XCTAssertEqual(connection.port, 2222)
        let endpoint = try connection.resolve(cancel: CancellationFlag())
        XCTAssertFalse(flow.continueWith(connection, endpoint: endpoint, home: nil, requestID: request.id))
        library.sshConnections = [connection]
        XCTAssertTrue(flow.continueWith(connection, endpoint: endpoint, home: nil, requestID: request.id))
        XCTAssertFalse(flow.continueWith(connection, endpoint: endpoint, home: nil, requestID: request.id))
        let discarded = try XCTUnwrap(flow.mapping)
        XCTAssertEqual(discarded.remoteRoot, request.address?.path)
        XCTAssertTrue(flow.leave())
        flow.finish(discarded, requestID: request.id, open: false)
        XCTAssertEqual(library.sshConnections, [connection])
        XCTAssertTrue(library.remoteMappings.isEmpty)
        let second = RemoteSetupRequest(browser, address: request.address, matches: [connection.id: endpoint])
        XCTAssertTrue(flow.begin(second, in: browser))
        XCTAssertEqual(flow.connection, connection)
        XCTAssertTrue(flow.continueWith(connection, endpoint: endpoint, home: nil, requestID: second.id))
        let mapping = try XCTUnwrap(flow.mapping)
        flow.finish(mapping, requestID: second.id, open: false)
        flow.finish(mapping, requestID: second.id, open: false)
        XCTAssertEqual(library.remoteMappings, [mapping])
        XCTAssertNil(flow.request)
        XCTAssertTrue(second.current(in: browser))
        browser.addressGeneration += 1
        XCTAssertFalse(second.current(in: browser))
        let third = RemoteSetupRequest(browser)
        browser.openTab(nil)
        XCTAssertFalse(third.current(in: browser))
    }

    @MainActor
    func testGuardRejectsFailedSaveAndHonorsCancelAndDiscard() async throws {
        let guardModel = RemoteEditGuard()
        guardModel.dirty = { true }
        XCTAssertFalse(guardModel.mayLeave { .alertFirstButtonReturn })
        XCTAssertFalse(guardModel.mayLeave { .alertThirdButtonReturn })
        XCTAssertTrue(guardModel.mayLeave { .alertSecondButtonReturn })
        guardModel.save = { true }
        XCTAssertTrue(guardModel.mayLeave { .alertThirdButtonReturn })
        guardModel.busy = { true }
        XCTAssertFalse(guardModel.mayLeave { .alertSecondButtonReturn })
    }

    @MainActor
    func testAddressOffersSetupForNoMappingAndReviewForDisabledRoot() async throws {
        let library = Library.shared
        let old = (library.sshConnections, library.remoteMappings)
        defer { (library.sshConnections, library.remoteMappings) = old }
        let browser = Browser()
        let connection = SSHConnection(source: .direct, host: "example.invalid", account: "fixture")
        library.sshConnections = [connection]
        let disabled = RemoteMapping(name: "disabled", connectionID: connection.id,
                                     remoteRoot: try RemotePath("/child"), enabled: false)
        for mappings in [[], [disabled]] as [[RemoteMapping]] {
            library.remoteMappings = mappings
            do {
                try await browser.openAddress("sftp://fixture@example.invalid/child")
                XCTFail("Expected a setup or review request")
            } catch let suggestion as RemoteSuggestion {
                XCTAssertEqual(suggestion.disabled, mappings)
                XCTAssertEqual(suggestion.request.matches.keys.first, connection.id)
                XCTAssertTrue(suggestion.request.current(in: browser))
                XCTAssertNil(browser.pane.remoteLocation)
            }
        }
    }

    @MainActor
    func testAddressDoesNotPreselectAChangedConnectionWithTheSameID() throws {
        let library = Library.shared
        let previous = (library.sshConnections, library.preferencesSection)
        defer { (library.sshConnections, library.preferencesSection) = previous }
        let browser = Browser()
        let original = SSHConnection(name: "A", source: .direct, host: "one.invalid", account: "test")
        library.sshConnections = [original]
        let request = RemoteSetupRequest(browser, address: try RemoteAddress("sftp://test@one.invalid/path"),
                                         matches: [original.id: try original.resolve(cancel: CancellationFlag())])
        let mapping = RemoteMapping(name: "test", connectionID: original.id, remoteRoot: try RemotePath("/"))
        XCTAssertTrue(request.canOpen(mapping, in: browser))
        library.sshConnections[0].host = "other.invalid"
        XCTAssertFalse(request.canOpen(mapping, in: browser))
        let flow = RemoteSetup()
        XCTAssertTrue(flow.begin(request, in: browser))
        XCTAssertEqual(flow.connection?.host, original.host)
        XCTAssertNotEqual(flow.connection?.id, original.id)
    }

    func testDirectoryVerificationIsInvalidatedByEditsAndLateResults() throws {
        var check = RemoteRootCheck()
        let home = try RemotePath("/home")
        let old = check.begin()
        check.reset()
        XCTAssertTrue(old.isCancelled)
        let current = check.begin()
        XCTAssertFalse(check.finish(old, directory: home))
        XCTAssertTrue(check.checking)
        XCTAssertNil(check.readable)
        XCTAssertTrue(check.finish(current, directory: home))
        XCTAssertEqual(check.readable, home)
        check.reset()
        XCTAssertNil(check.readable)
        let failed = check.begin()
        XCTAssertTrue(check.finish(failed, directory: nil))
        XCTAssertFalse(check.checking)
        XCTAssertNil(check.readable)
        check.reset(selected: try RemotePath("/caf\u{e9}"))
        XCTAssertTrue(check.verified("/caf\u{e9}"))
        XCTAssertFalse(check.verified("/cafe\u{301}"), "Remote filenames compare byte for byte")
    }

    @MainActor
    func testNewWizardSupersedesPendingOpenWithoutDiscardingSavedMapping() async throws {
        let library = Library.shared
        let old = (library.sshConnections, library.remoteMappings, library.preferencesSection,
                   library.editingRemoteMaps, library.selectedRemoteMapID)
        defer {
            (library.sshConnections, library.remoteMappings, library.preferencesSection,
             library.editingRemoteMaps, library.selectedRemoteMapID) = old
        }
        let connection = SSHConnection(name: "Test", source: .direct, host: "example.invalid", account: "test")
        library.sshConnections = [connection]
        library.remoteMappings = []
        let browser = Browser()
        let flow = RemoteSetup()
        let first = RemoteSetupRequest(browser)
        let second = RemoteSetupRequest(browser)
        XCTAssertTrue(flow.begin(first, in: browser))
        let endpoint = try connection.resolve(cancel: CancellationFlag())
        XCTAssertTrue(flow.continueWith(connection, endpoint: endpoint, home: nil, requestID: first.id))
        var saved = try XCTUnwrap(flow.mapping)
        saved.trigger = .manual
        let connected = expectation(description: "second request while opening")
        flow.finish(saved, requestID: first.id) { _ in
            XCTAssertTrue(flow.begin(second, in: browser))
            connected.fulfill()
        }
        await fulfillment(of: [connected], timeout: 2)
        XCTAssertEqual(library.remoteMappings, [saved])
        XCTAssertEqual(flow.request?.id, second.id)
        XCTAssertNil(browser.pane.remoteLocation)
        XCTAssertTrue(second.current(in: browser))
    }

    func testDeepestRemoteRootIncludesDisabledAndTiedChoices() throws {
        let id = UUID()
        let outer = RemoteMapping(name: "A", connectionID: id, remoteRoot: try RemotePath("/"))
        let inner = RemoteMapping(name: "B", connectionID: id, remoteRoot: try RemotePath("/sub"), enabled: false)
        let path = try RemotePath("/sub/dir")
        XCTAssertEqual(RemoteSetupRequest.nearest([outer, inner], to: path), [inner])
        var copy = inner
        copy.id = UUID()
        copy.enabled = true
        XCTAssertEqual(RemoteSetupRequest.nearest([outer, inner, copy], to: path), [inner, copy])
        XCTAssertThrowsError(try RemoteAddress("sftp://user:secret@example.invalid/"))
    }
}
