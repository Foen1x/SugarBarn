import FileCore
import Foundation
import XCTest
@testable import SugarBarn

final class RemoteMountTests: XCTestCase {
    func testSSHFSVersionRequiresRemoteLinkContainment() {
        XCTAssertThrowsError(try SSHFSProvider.validateVersion("SSHFS version 3.7.5\nFUSE library version 3.18.0"))
        XCTAssertNoThrow(try SSHFSProvider.validateVersion("SSHFS version 3.7.6\n"))
        XCTAssertNoThrow(try SSHFSProvider.validateVersion("SSHFS version 3.7.7 (macFUSE)\n"))
        XCTAssertThrowsError(try SSHFSProvider.validateVersion("FUSE library version 4.0.0"))
    }

    func testUnavailableMacFUSEExplainsHowToEnableTheExtension() {
        let diagnostic = "mount_macfuse: the file system is not available (1)\nWARNING: failed to set FD_CLOEXEC on fuse device: Bad file descriptor\n"
        let message = SSHFSProvider.mountFailure(diagnostic).localizedDescription
        XCTAssertTrue(message.contains("隐私与安全性"))
        XCTAssertTrue(message.contains("按系统提示重启"))
        XCTAssertTrue(message.contains("可继续在应用内访问"))
        XCTAssertEqual(SSHFSProvider.mountFailure("Permission denied\n").localizedDescription, "Permission denied")
    }

    func testMountPointRejectsOccupiedDirectoriesAndDuplicateVolumeNames() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = try RemoteMountTarget(mapping: fixture(using: directory))
        let other = SystemMountRecord(path: directory.path, source: "another-volume", kind: "smbfs", identity: "1:2", readOnly: true)
        XCTAssertThrowsError(try target.validate(mounted: [other], names: [])) {
            XCTAssertTrue($0.localizedDescription.contains("挂载点已被其他卷占用"))
        }
        XCTAssertThrowsError(try target.validate(mounted: [], names: ["同名卷"])) {
            XCTAssertTrue($0.localizedDescription.contains("已有同名系统卷"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        _ = try target.validate(mounted: [], names: [])
        let data = Data("local only".utf8)
        let file = directory.appendingPathComponent("existing")
        try data.write(to: file)
        XCTAssertThrowsError(try target.validate(mounted: [], names: []))
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testActualSystemTableAndVerifiedMountOwnership() throws {
        XCTAssertTrue(try SystemMountRecord.mounted().contains { $0.path == "/" })
        let directory = URL(fileURLWithPath: "/Volumes/SugarBarnTest", isDirectory: true)
        var mapping = try fixture(using: directory)
        mapping.readOnly = true
        let target = try RemoteMountTarget(mapping: mapping)
        let writable = SystemMountRecord(path: directory.path, source: target.marker, kind: "macfuse", identity: "1:2", readOnly: false)
        let foreign = SystemMountRecord(path: directory.path, source: "other", kind: "macfuse", identity: "3:4", readOnly: true)
        let correct = SystemMountRecord(path: directory.path, source: target.marker, kind: "macfuse", identity: "5:6", readOnly: true)
        XCTAssertNil(target.current(in: [writable, foreign]))
        XCTAssertEqual(target.owned(in: [writable]), writable)
        XCTAssertEqual(target.current(in: [foreign, correct]), correct)

        if let mountPoint = ProcessInfo.processInfo.environment["MACOSPLORER_CASE_SENSITIVE_VOLUME"] {
            let liveDirectory = URL(fileURLWithPath: mountPoint, isDirectory: true)
            let liveTarget = try RemoteMountTarget(mapping: fixture(using: liveDirectory))
            XCTAssertThrowsError(try liveTarget.validate(mounted: SystemMountRecord.mounted(), names: [])) {
                XCTAssertTrue($0.localizedDescription.contains("挂载点已被其他卷占用"), $0.localizedDescription)
            }
        }
    }

    @MainActor
    func testMissingProviderKeepsApplicationMappingWithoutExposingLocalPath() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let mapping = try fixture(using: directory)
        let library = Library.shared
        library.remoteMappings.append(mapping)
        defer { library.remoteMappings.removeAll { $0.id == mapping.id } }
        let mounts = RemoteMounts(detectProvider: { SSHFSProvider(executable: nil, extensionInstalled: false) })
        mounts.mount(mapping)
        XCTAssertEqual(mounts.status[mapping.id], .failed("系统缺少 SSHFS，可继续在应用内访问"))
        XCTAssertNil(mounts.verifiedLocation(mapping))
        XCTAssertFalse(mounts.isUnverifiedMountDestination(directory.appendingPathComponent("file")))
        XCTAssertFalse(mounts.isUnverifiedMountDestination(directory.appendingPathExtension("other")))
        XCTAssertTrue(library.remoteMappings.contains(mapping))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    @MainActor
    func testProtectsPreviouslyMountedPathAfterEjectionAndAllowsNewPath() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let mapping = try fixture(using: directory)
        let target = try RemoteMountTarget(mapping: mapping)
        let actual = directory.resolvingSymlinksInPath()
        var records = [SystemMountRecord(path: actual.path, source: target.marker, kind: "macfuse", identity: "1:2", readOnly: false)]
        let mounts = RemoteMounts(readMounts: { records }, detectProvider: { SSHFSProvider(executable: nil, extensionInstalled: false) })
        let library = Library.shared
        library.remoteMappings.append(mapping)
        defer { library.remoteMappings.removeAll { $0.id == mapping.id } }
        mounts.refresh([mapping])
        XCTAssertEqual(mounts.displayStatus(for: mapping), .previousMount)
        XCTAssertTrue(mounts.canEject(mapping))
        XCTAssertTrue(mounts.isUnverifiedMountDestination(actual.appendingPathComponent("download")))

        records.removeAll()
        mounts.refresh([mapping])
        XCTAssertEqual(mounts.displayStatus(for: mapping), .idle)
        XCTAssertFalse(mounts.canEject(mapping))
        XCTAssertTrue(mounts.isUnverifiedMountDestination(directory.appendingPathComponent("download")))
        XCTAssertNil(mounts.verifiedLocation(mapping))

        var moved = mapping
        moved.mount?.mountPoint = directory.appendingPathExtension("new")
        let mappingIndex = try XCTUnwrap(library.remoteMappings.firstIndex(of: mapping))
        library.remoteMappings[mappingIndex] = moved
        XCTAssertFalse(mounts.isUnverifiedMountDestination(directory.appendingPathComponent("download")))
        XCTAssertFalse(mounts.isUnverifiedMountDestination(directory.appendingPathExtension("new").appendingPathComponent("download")))
    }

    @MainActor
    func testProtectsMissingDestinationsUnderAPathAliasAfterEjection() throws {
        let manager = FileManager.default
        var roots = [manager.temporaryDirectory]
        if let path = ProcessInfo.processInfo.environment["MACOSPLORER_CASE_SENSITIVE_VOLUME"] {
            roots.append(URL(fileURLWithPath: path, isDirectory: true))
        }
        for root in roots {
            let base = try FileOperations.create(in: root, name: UUID().uuidString, isDirectory: true)
            defer { try? manager.removeItem(at: base) }
            let mount = try FileOperations.create(in: base, name: "MountedCase", isDirectory: true)
            let alias = base.appendingPathComponent("mountedcase", isDirectory: true)
            let sibling = try FileOperations.create(in: base, name: "MountedCase-old", isDirectory: true)
            let link = base.appendingPathComponent("linked")
            try manager.createSymbolicLink(at: link, withDestinationURL: mount)
            let mapping = try fixture(using: mount)
            let target = try RemoteMountTarget(mapping: mapping)
            let record = SystemMountRecord(path: mount.resolvingSymlinksInPath().path, source: target.marker,
                                           kind: "macfuse", identity: "1:2", readOnly: false)
            var records = [record]
            let mounts = RemoteMounts(readMounts: { records })
            let library = Library.shared
            library.remoteMappings.append(mapping)
            defer { library.remoteMappings.removeAll { $0.id == mapping.id } }
            mounts.refresh([mapping])
            records.removeAll()
            mounts.refresh([mapping])

            let caseSensitive = try XCTUnwrap(base.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                .volumeSupportsCaseSensitiveNames)
            XCTAssertEqual(mounts.isUnverifiedMountDestination(alias.appendingPathComponent("missing/new")), !caseSensitive)
            XCTAssertTrue(mounts.isUnverifiedMountDestination(link.appendingPathComponent("missing/new")))
            XCTAssertFalse(mounts.isUnverifiedMountDestination(sibling.appendingPathComponent("missing/new")))
        }
    }

    @MainActor
    func testEjectedMountDestinationStaysProtectedWhenTheAppReopens() throws {
        let suite = "SugarBarn.RemoteMountTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let mapping = try fixture(using: directory)
        let target = try RemoteMountTarget(mapping: mapping)
        let record = SystemMountRecord(path: directory.resolvingSymlinksInPath().path, source: target.marker,
                                       kind: "macfuse", identity: "1:2", readOnly: false)
        let unusedDirectory = directory.appendingPathExtension("unused")
        let unusedMapping = try fixture(using: unusedDirectory)
        let library = Library.shared
        library.remoteMappings += [mapping, unusedMapping]
        defer { library.remoteMappings.removeAll { $0.id == mapping.id || $0.id == unusedMapping.id } }

        let previous = RemoteMounts(readMounts: { [record] }, historyDefaults: defaults)
        previous.refresh([mapping, unusedMapping])

        let reopened = RemoteMounts(readMounts: { [] }, historyDefaults: defaults)
        let destination = directory.appendingPathComponent("new")
        XCTAssertTrue(reopened.isUnverifiedMountDestination(destination))
        XCTAssertFalse(reopened.isUnverifiedMountDestination(unusedDirectory))

        reopened.forgetMounts([mapping.id])
        let afterRemoval = RemoteMounts(readMounts: { [] }, historyDefaults: defaults)
        XCTAssertFalse(afterRemoval.isUnverifiedMountDestination(destination))
    }

    @MainActor
    func testReleaseCanResumeAPausedQueueAndWaitForItsTransfer() async throws {
        let manager = FileManager.default
        let directory = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: directory) }
        let mount = try FileOperations.create(in: directory, name: "mount", isDirectory: true)
        let destination = try FileOperations.create(in: directory, name: "destination", isDirectory: true)
        let source = mount.appendingPathComponent("receipt.txt")
        let content = Data("finish before releasing".utf8)
        try content.write(to: source)
        let mapping = try fixture(using: mount)
        let target = try RemoteMountTarget(mapping: mapping)
        var records = [SystemMountRecord(path: mount.resolvingSymlinksInPath().path, source: target.marker,
                                         kind: "macfuse", identity: "1:2", readOnly: false)]
        let mounts = RemoteMounts(readMounts: { records })
        let library = Library.shared
        library.remoteMappings.append(mapping)
        defer { library.remoteMappings.removeAll { $0.id == mapping.id } }
        mounts.refresh([mapping])
        records.removeAll()

        let center = OperationCenter.shared
        let remote = RemoteTransfers.shared
        let previousLocalPause = center.pauseRequested
        let previousRemotePause = remote.paused
        defer {
            center.activeTransfers(at: mount).forEach { center.cancel($0) }
            center.setPaused(previousLocalPause)
            remote.setPaused(previousRemotePause)
        }
        center.setPaused(true)
        remote.setPaused(true)
        center.enqueue([TransferItem(reference: FileReference(source))], target: destination, kind: .copy)
        XCTAssertEqual(center.activeTransfers(at: mount).count, 1)

        var contentAtRelease: Data?
        mounts.release(mapping, confirm: { alert in
            XCTAssertEqual(alert.buttons.first?.title, "继续队列，任务完成后断开")
            XCTAssertTrue(alert.informativeText.contains("destination"))
            XCTAssertTrue(mounts.releasing.contains(mapping.id))
            XCTAssertTrue(center.pauseRequested)
            return .alertFirstButtonReturn
        }, then: {
            contentAtRelease = try? Data(contentsOf: destination.appendingPathComponent(source.lastPathComponent))
        })

        let deadline = ContinuousClock().now + .seconds(5)
        while mounts.releasing.contains(mapping.id), ContinuousClock().now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(mounts.releasing.contains(mapping.id))
        XCTAssertFalse(center.pauseRequested)
        XCTAssertFalse(remote.paused)
        XCTAssertEqual(contentAtRelease, content)
        XCTAssertTrue(center.activeTransfers(at: mount).isEmpty)
        XCTAssertEqual(mounts.status[mapping.id], .idle)
    }

    @MainActor
    func testLiveSSHFSRejectsConflictAndRemountsAfterEjection() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["MACOSPLORER_VERIFY_SSHFS"] == "1" else {
            throw XCTSkip("启用 MACOSPLORER_VERIFY_SSHFS 以运行真实系统卷验收。")
        }
        let provider = SSHFSProvider.detected
        guard provider.available else { throw FileProblem(provider.title) }
        let port = try XCTUnwrap(environment["MACOSPLORER_SSH_FIXTURE_PORT"].flatMap(Int.init))
        let fixturePath = try XCTUnwrap(environment["MACOSPLORER_SSH_FIXTURE_DIR"])
        let helper = try XCTUnwrap(environment["MACOSPLORER_SSH_HELPER"])
        let fixture = URL(fileURLWithPath: fixturePath, isDirectory: true)
        let connection = SSHConnection(name: "F37 验收", source: .direct, host: "127.0.0.1", port: port, account: "macprobe",
                                       authentication: .key, identityFile: fixture.appendingPathComponent("client"))
        let endpoint = try connection.resolve(cancel: CancellationFlag())
        let trust = try RemoteAuthentication.trustFile(for: connection.id, endpoint: endpoint)
        let trustDirectory = trust.deletingLastPathComponent()
        let manager = FileManager.default
        let base = try FileOperations.create(in: manager.temporaryDirectory, name: "F37-\(UUID())", isDirectory: true)
        let localRoot = base.resolvingSymlinksInPath().path
        let occupied = base.appendingPathComponent("已有目录", isDirectory: true)
        let chosen = base.appendingPathComponent("挂载 点", isDirectory: true)
        let volumeName = "F37-\(UUID().uuidString.prefix(8))"
        var mapping = RemoteMapping(name: volumeName, connectionID: connection.id, remoteRoot: try RemotePath("/fixture-data/team docs"),
                                    trigger: .manual, readOnly: true,
                                    mount: RemoteMountConfiguration(volumeName: volumeName, mountPoint: occupied))
        let library = Library.shared
        let sessions = RemoteSessions(askPassExecutable: URL(fileURLWithPath: helper))
        let mounts = RemoteMounts(sessions: sessions)
        defer {
            sessions.disconnect(mapping)
            library.remoteMappings.removeAll { $0.id == mapping.id }
            library.sshConnections.removeAll { $0.id == connection.id }
            try? manager.removeItem(at: trustDirectory)
            if let records = try? SystemMountRecord.mounted() {
                for record in records where record.source == "Macosplorer-" + mapping.id.uuidString
                    && record.path.hasPrefix(localRoot + "/") && record.isFUSE {
                    try? SSHFSMountProcess.unmount(URL(fileURLWithPath: record.path, isDirectory: true), expected: record)
                }
                mounts.refresh([mapping])
                if let remainder = try? SystemMountRecord.mounted(),
                   !remainder.contains(where: { $0.path == localRoot || $0.path.hasPrefix(localRoot + "/") }),
                   mounts.status[mapping.id] != .mounting { try? manager.removeItem(at: base) }
            }
        }
        try manager.createDirectory(at: occupied, withIntermediateDirectories: false)
        let marker = occupied.appendingPathComponent("保留内容.txt")
        let markerData = Data("existing directory\n".utf8)
        try markerData.write(to: marker)
        try manager.createDirectory(at: trustDirectory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let hostKey = try String(contentsOf: fixture.appendingPathComponent("host.pub"), encoding: .utf8)
        try Data(("[127.0.0.1]:\(port) " + hostKey).utf8).write(to: trust)
        library.sshConnections.append(connection)
        library.remoteMappings.append(mapping)

        mounts.mount(mapping)
        guard case .failed(let reason) = try await waitForMount(mapping, using: mounts) else {
            return XCTFail("占用的挂载目录应拒绝挂载。")
        }
        XCTAssertTrue(reason.contains("空目录"), reason)
        XCTAssertEqual(try Data(contentsOf: marker), markerData)
        XCTAssertNil(mounts.verifiedLocation(mapping))
        mapping.mount?.mountPoint = chosen
        let index = try XCTUnwrap(library.remoteMappings.firstIndex(where: { $0.id == mapping.id }))
        library.remoteMappings[index] = mapping

        for _ in 0..<2 {
            mounts.mount(mapping)
            guard case .mounted(let path, let record) = try await waitForMount(mapping, using: mounts) else {
                return XCTFail(mounts.displayStatus(for: mapping).label)
            }
            XCTAssertTrue(record.readOnly)
            XCTAssertEqual(path.path, chosen.resolvingSymlinksInPath().path)
            XCTAssertEqual(mounts.verifiedLocation(mapping), path)
            let file = path.appendingPathComponent("中文").appendingPathComponent("known file.txt")
            let read = try CommandExecution.run(URL(fileURLWithPath: "/bin/cat"), arguments: [file.path],
                                                environment: environment, timeout: 8, cancel: CancellationFlag())
            XCTAssertEqual(read.code, 0)
            XCTAssertEqual(read.output, Data("fixture file\n".utf8))
            try SSHFSMountProcess.unmount(path, expected: record)
            mounts.refresh([mapping])
            XCTAssertNil(mounts.verifiedLocation(mapping))
            XCTAssertTrue(mounts.isUnverifiedMountDestination(path))
            XCTAssertTrue(try manager.contentsOfDirectory(atPath: path.path).isEmpty)
        }
    }

    @MainActor
    private func waitForMount(_ mapping: RemoteMapping, using mounts: RemoteMounts) async throws -> RemoteMounts.Status {
        let deadline = ContinuousClock().now + .seconds(45)
        while mounts.status[mapping.id] == .mounting, ContinuousClock().now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let status = try XCTUnwrap(mounts.status[mapping.id])
        XCTAssertNotEqual(status, .mounting, "等待系统挂载超时。")
        return status
    }

    private func fixture(using directory: URL) throws -> RemoteMapping {
        RemoteMapping(name: "验收映射", connectionID: UUID(), remoteRoot: try RemotePath("/fixture"),
                      mount: RemoteMountConfiguration(volumeName: "同名卷", mountPoint: directory))
    }
}
