import Foundation
import XCTest
@testable import FileCore

final class SSHConnectionTests: XCTestCase {
    func testRemotePathsPairByComponentsAndPreserveUnicode() throws {
        let root = try RemotePath("/srv/北岸品牌")
        let paired = try RemotePath("/srv/北岸品牌/印刷 定稿")
        XCTAssertEqual(paired.relative(to: root), ["印刷 定稿"])
        XCTAssertNil(try RemotePath("/srv/北岸品牌-归档").relative(to: root))
        XCTAssertEqual(try paired.appending("文件\n名").name, "文件\n名")
        XCTAssertThrowsError(try root.appending(".."))
    }

    func testCopiedAddressesPreserveAccountPortAndUnicodePath() throws {
        let endpoint = try SSHResolvedEndpoint.parse(Data("hostname team.example\nport 2222\nuser lin\n".utf8))
        let path = try RemotePath("/srv/北岸/印刷 定稿")
        let configuration = SSHConnection(source: .openSSH, alias: "studio")
        for scheme in ["sftp", "scp"] {
            let address = try RemoteAddress(try XCTUnwrap(RemoteAddress.url(scheme: scheme, endpoint: endpoint, path: path)))
            XCTAssertEqual(address.path, path)
            XCTAssertEqual(address.account, "lin")
            XCTAssertEqual(address.port, 2222)
            XCTAssertTrue(address.matches(connection: configuration, endpoint: endpoint))
        }
        XCTAssertTrue(try RemoteAddress("studio:/srv/北岸/印刷 定稿").matches(connection: configuration, endpoint: endpoint))
        XCTAssertFalse(try RemoteAddress("sftp://lin@team.example/srv/北岸").matches(connection: configuration, endpoint: endpoint))
    }

    func testAskPassTrustsOnlyTheReviewedHostFingerprintAndMatchesTheAccount() throws {
        let endpoint = try SSHResolvedEndpoint.parse(Data("hostname fixture\nport 2222\nuser localtest\n".utf8))
        let prompt = """
        The authenticity of host '[fixture]:2222 (127.0.0.1)' can't be established.
        ED25519 key fingerprint is SHA256:abcdefghijklmnopqrstuvwxyz123456789.
        Are you sure you want to continue connecting (yes/no/[fingerprint])?
        """
        let pending = try SSHAskPassBroker(endpoint: endpoint, password: "test fixture password")
        XCTAssertEqual(try SSHAskPassBroker.ask(at: pending.socket, prompt: prompt), Data())
        let expected = try XCTUnwrap(pending.challenge)
        XCTAssertEqual(expected.fingerprint, "SHA256:abcdefghijklmnopqrstuvwxyz123456789")
        let trusted = try SSHAskPassBroker(endpoint: endpoint, password: "test fixture password", approval: expected)
        XCTAssertEqual(try SSHAskPassBroker.ask(at: trusted.socket, prompt: prompt), Data("yes".utf8))
        XCTAssertEqual(try SSHAskPassBroker.ask(at: trusted.socket, prompt: prompt.replacingOccurrences(of: "fixture", with: "another")), Data())
        XCTAssertEqual(try SSHAskPassBroker.ask(at: trusted.socket, prompt: "other@fixture's password: "), Data())
        XCTAssertEqual(try SSHAskPassBroker.ask(at: trusted.socket, prompt: "localtest@fixture's password: "),
                       Data("test fixture password".utf8))
    }

    func testLiveSSHFixtureDistinguishesSFTPOnlyAndRootPermissions() throws {
        let values = ProcessInfo.processInfo.environment
        guard let port = values["MACOSPLORER_SSH_FIXTURE_PORT"].flatMap(Int.init),
              let path = values["MACOSPLORER_SSH_FIXTURE_DIR"],
              let helper = values["MACOSPLORER_SSH_HELPER"] else {
            throw XCTSkip("启用本机 SSH 测试容器以运行此项。")
        }
        let fixture = URL(fileURLWithPath: path, isDirectory: true)
        let key = fixture.appendingPathComponent("client")
        let hosts = fixture.appendingPathComponent("known_hosts")
        let serverKey = try String(contentsOf: fixture.appendingPathComponent("host.pub"), encoding: .utf8)
        try Data(("[127.0.0.1]:\(port) " + serverKey).utf8).write(to: hosts)
        let cancel = CancellationFlag()
        let root = try RemotePath("/fixture-data/team docs/中文")
        let connection = SSHConnection(source: .direct, host: "127.0.0.1", port: port, account: "macprobe",
                                       authentication: .key, identityFile: key)

        let endpoint = try connection.resolve(cancel: cancel)
        XCTAssertEqual(endpoint.port, port)
        let candidateHosts = fixture.appendingPathComponent("candidate-\(UUID()).known_hosts")
        defer { try? FileManager.default.removeItem(at: candidateHosts) }
        let unconfirmed = try SSHAskPassBroker(endpoint: endpoint, password: nil)
        var candidateOptions = SSHLaunchOptions(knownHosts: candidateHosts, acceptNewHostThroughAskPass: true,
            askPassExecutable: URL(fileURLWithPath: helper), askPassSocket: unconfirmed.socket, resolvedEndpoint: endpoint)
        XCTAssertFalse(try connection.testShell(options: candidateOptions, cancel: cancel).available)
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidateHosts.path))
        let challenge = try XCTUnwrap(unconfirmed.challenge)
        let confirmed = try SSHAskPassBroker(endpoint: endpoint, password: nil, approval: challenge)
        candidateOptions.askPassSocket = confirmed.socket
        let approved = try withExtendedLifetime(confirmed) { try connection.testShell(options: candidateOptions, cancel: cancel) }
        XCTAssertTrue(approved.available, approved.detail)
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidateHosts.path))

        let options = SSHLaunchOptions(knownHosts: hosts, resolvedEndpoint: endpoint)
        let probe = try connection.probe(root: root, options: options, cancel: cancel)
        XCTAssertTrue(probe.login.available, probe.login.detail)
        XCTAssertTrue(probe.sftp.available, probe.sftp.detail)
        XCTAssertTrue(probe.root.available, probe.root.detail)
        let client = try connection.connectSFTP(options: options, cancel: cancel)
        defer { client.close() }
        XCTAssertEqual(try client.entries(in: root, cancel: cancel).map(\.name), ["known file.txt"])
        let missing = try connection.probe(root: RemotePath("/fixture-data/nope"), options: options, cancel: cancel)
        XCTAssertTrue(missing.root.detail.contains("不存在"), missing.root.detail)

        var limited = connection
        limited.account = "ftponly"
        let limitedOptions = try SSHLaunchOptions(knownHosts: hosts, resolvedEndpoint: limited.resolve(cancel: cancel))
        let limitedProbe = try limited.probe(root: RemotePath("/fixture-data/restricted"), options: limitedOptions, cancel: cancel)
        XCTAssertFalse(limitedProbe.login.available)
        XCTAssertTrue(limitedProbe.sftp.available, limitedProbe.sftp.detail)
        XCTAssertTrue(limitedProbe.root.detail.contains("无读取权限"), limitedProbe.root.detail)

        if let readOnlyPort = values["MACOSPLORER_READ_ONLY_SFTP_PORT"].flatMap(Int.init) {
            limited.port = readOnlyPort
            let readOnlyHosts = fixture.appendingPathComponent("readonly-\(UUID()).known_hosts")
            defer { try? FileManager.default.removeItem(at: readOnlyHosts) }
            try Data(("[127.0.0.1]:\(readOnlyPort) " + serverKey).utf8).write(to: readOnlyHosts)
            let readOnlyOptions = try SSHLaunchOptions(knownHosts: readOnlyHosts, resolvedEndpoint: limited.resolve(cancel: cancel))
            let readOnly = try limited.connectSFTP(options: readOnlyOptions, cancel: cancel)
            defer { readOnly.close() }
            XCTAssertEqual(try readOnly.entries(in: root, cancel: cancel).map(\.name), ["known file.txt"])
            let home = try readOnly.home(cancel: cancel)
            let before = try readOnly.entries(in: home, cancel: cancel).map(\.path)
            XCTAssertEqual(try readOnly.directoryWriteRestriction(home, cancel: cancel), "服务器拒绝写入")
            XCTAssertEqual(try readOnly.entries(in: home, cancel: cancel).map(\.path), before)
        }

        var passwordConnection = connection
        passwordConnection.identityFile = nil
        passwordConnection.authentication = .password
        let password = try String(contentsOf: fixture.appendingPathComponent("password"), encoding: .utf8)
            .trimmingCharacters(in: .newlines)
        let credential = try SSHAskPassBroker(endpoint: endpoint, password: password)
        let passwordOptions = SSHLaunchOptions(knownHosts: hosts, askPassExecutable: URL(fileURLWithPath: helper),
                                               askPassSocket: credential.socket, resolvedEndpoint: endpoint)
        let authentication = try withExtendedLifetime(credential) {
            try passwordConnection.testShell(options: passwordOptions, cancel: cancel)
        }
        XCTAssertTrue(authentication.available, authentication.detail)
    }

    func testLiveTerminalReportsDirectoryAfterInteractiveChange() throws {
        let values = ProcessInfo.processInfo.environment
        guard let port = values["MACOSPLORER_SSH_FIXTURE_PORT"].flatMap(Int.init),
              let path = values["MACOSPLORER_SSH_FIXTURE_DIR"] else {
            throw XCTSkip("启用本机 SSH 测试容器以运行此项。")
        }
        let fixture = URL(fileURLWithPath: path, isDirectory: true)
        let extraAccounts = values["MACOSPLORER_SSH_FIXTURE_SHELL_ACCOUNTS"]?.split(separator: ",").map(String.init) ?? []
        for account in ["macprobe"] + extraAccounts {
            let connection = SSHConnection(source: .direct, host: "127.0.0.1", port: port, account: account,
                                           authentication: .key, identityFile: fixture.appendingPathComponent("client"))
            let cancel = CancellationFlag()
            let endpoint = try connection.resolve(cancel: cancel)
            let hostKey = try String(contentsOf: fixture.appendingPathComponent("host.pub"), encoding: .utf8)
            let trust = fixture.appendingPathComponent("terminal-\(UUID()).known_hosts")
            defer { try? FileManager.default.removeItem(at: trust) }
            try Data(("[127.0.0.1]:\(port) " + hostKey).utf8).write(to: trust)
            let options = SSHLaunchOptions(knownHosts: trust, resolvedEndpoint: endpoint)
            let start = try RemotePath("/fixture-data/team docs")
            let target = try start.appending("中文")
            let input = Pipe()
            let output = Pipe()
            let ssh = Process()
            ssh.executableURL = OpenSSH.executable
            ssh.arguments = try connection.terminalArguments(at: start, options: options)
            ssh.environment = connection.launchEnvironment(options)
            ssh.standardInput = input
            ssh.standardOutput = output
            ssh.standardError = output
            try ssh.run()
            defer { if ssh.isRunning { ssh.terminate() } }
            try input.fileHandleForWriting.write(contentsOf: Data(("cd " + TerminalQuoting.word(target.absolute) + "\nexit\n").utf8))
            try input.fileHandleForWriting.close()
            let transcript = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            ssh.waitUntilExit()
            let states = transcript.components(separatedBy: "\u{1B}]7;").dropFirst().compactMap { token -> String? in
                guard let end = token.firstIndex(of: "\u{07}") else { return nil }
                return URLComponents(string: String(token[..<end]))?.path
            }
            XCTAssertTrue(states.contains(start.absolute), transcript)
            XCTAssertTrue(states.contains(target.absolute), transcript)
            XCTAssertEqual(ssh.terminationStatus, 0)
        }
    }
}
