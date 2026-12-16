import FileCore
import CryptoKit
import Foundation
import Security

@MainActor
final class RemoteCredentials {
    static let shared = RemoteCredentials()
    // Keep the service name so saved SSH credential IDs still resolve after a bundle ID change.
    private let service = "io.github.llmstudy.macosplorer.ssh"
    private var sessionPasswords: [UUID: (peer: SSHPeer, password: String)] = [:]
    private var sessionPassphrases: [UUID: (file: URL, passphrase: String)] = [:]

    func passphrase(for connection: SSHConnection) -> String? {
        guard connection.authentication == .key, let saved = sessionPassphrases[connection.id], saved.file == connection.identityFile else { return nil }
        return saved.passphrase
    }

    func password(for connection: SSHConnection, endpoint: SSHResolvedEndpoint) throws -> String? {
        guard connection.authentication == .password else { return nil }
        if let saved = sessionPasswords[connection.id], saved.peer == endpoint.peer { return saved.password }
        guard let credential = connection.credentialID, connection.credentialEndpoint == endpoint.peer else { return nil }
        var query = query(for: credential)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        try validate(status)
        return (value as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    func save(_ password: String?, for connection: inout SSHConnection, endpoint: SSHResolvedEndpoint, remember: Bool) throws {
        if connection.authentication == .key, let file = connection.identityFile {
            if let secret = password ?? passphrase(for: connection) { sessionPassphrases[connection.id] = (file, secret) }
        } else {
            sessionPassphrases[connection.id] = nil
        }
        let previous = connection.credentialID
        if connection.authentication != .password {
            if let previous { try remove(previous) }
            connection.credentialID = nil
            connection.credentialEndpoint = nil
            sessionPasswords[connection.id] = nil
        } else if remember {
            if let password = try password ?? self.password(for: connection, endpoint: endpoint) {
                let id = previous ?? UUID()
                let query = query(for: id)
                let value = Data(password.utf8)
                var credentials = query
                credentials[kSecValueData as String] = value
                let result = SecItemAdd(credentials as CFDictionary, nil)
                if result == errSecDuplicateItem {
                    try validate(SecItemUpdate(query as CFDictionary, [kSecValueData as String: value] as CFDictionary))
                } else { try validate(result) }
                connection.credentialID = id
                connection.credentialEndpoint = endpoint.peer
            } else if connection.credentialEndpoint != endpoint.peer, let previous {
                try remove(previous)
                connection.credentialID = nil
                connection.credentialEndpoint = nil
            }
            sessionPasswords[connection.id] = nil
        } else {
            let retained = try password ?? self.password(for: connection, endpoint: endpoint)
            if let previous { try remove(previous) }
            connection.credentialID = nil
            connection.credentialEndpoint = nil
            sessionPasswords[connection.id] = retained.map { (endpoint.peer, $0) }
        }
    }

    func forget(_ connection: SSHConnection) throws {
        if let id = connection.credentialID { try remove(id) }
        sessionPasswords[connection.id] = nil
        sessionPassphrases[connection.id] = nil
    }

    private func remove(_ id: UUID) throws {
        let code = SecItemDelete(query(for: id) as CFDictionary)
        if code != errSecItemNotFound { try validate(code) }
    }

    private func query(for id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id.uuidString]
    }

    private func validate(_ code: OSStatus) throws {
        guard code == errSecSuccess else {
            let detail = SecCopyErrorMessageString(code, nil) as String? ?? String(code)
            throw FileProblem("无法访问系统钥匙串 · " + detail)
        }
    }
}

struct RemoteProbeOutcome: Sendable {
    let probe: SSHProbe
    let challenge: SSHHostChallenge?

    var hostChanged: Bool {
        probe.login.detail.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") ||
            probe.sftp.detail.contains("REMOTE HOST IDENTIFICATION HAS CHANGED")
    }
}

enum RemoteAuthentication {
    static func trustDirectory(for connectionID: UUID) -> URL {
        SugarBarnStorage.url(for: "SSH", directoryHint: .isDirectory)
            .appendingPathComponent(connectionID.uuidString, isDirectory: true)
    }

    static func trustFile(for connectionID: UUID, endpoint: SSHResolvedEndpoint) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(endpoint.peer)
        let name = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return trustDirectory(for: connectionID).appendingPathComponent(name + ".known_hosts")
    }

    static func probe(_ connection: SSHConnection, endpoint: SSHResolvedEndpoint, root: RemotePath?, password: String?, reviewNewKey: Bool = false,
                      approval: SSHHostChallenge? = nil, helper: URL? = nil, cancel: CancellationFlag) throws -> RemoteProbeOutcome {
        let broker = try SSHAskPassBroker(endpoint: endpoint, password: connection.authentication == .password ? password : nil,
                                         keyPath: connection.authentication == .key ? connection.identityFile?.path : nil,
                                         keyPassphrase: connection.authentication == .key ? password : nil, approval: approval)
        var options = try options(for: connection, endpoint: endpoint, broker: broker, helper: helper)
        var temporary: URL?
        if reviewNewKey || approval != nil {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SugarBarn-ssh-trust-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            temporary = directory
            options.knownHosts = directory.appendingPathComponent("known_hosts")
        }
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        let result = try connection.probe(root: root, options: options, cancel: cancel)
        if let approval {
            try cancel.check()
            guard broker.challenge == approval, let candidate = options.knownHosts,
                  let key = try? Data(contentsOf: candidate), !key.isEmpty else {
                throw FileProblem("服务器未提供已确认的主机指纹，请再次核对。")
            }
            let pinned = try trustFile(for: connection.id, endpoint: endpoint)
            try FileManager.default.createDirectory(at: pinned.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try key.write(to: pinned, options: .atomic)
        }
        return RemoteProbeOutcome(probe: result, challenge: approval == nil ? broker.challenge : nil)
    }

    static func options(for connection: SSHConnection, endpoint: SSHResolvedEndpoint, broker: SSHAskPassBroker,
                        helper selectedHelper: URL? = nil) throws -> SSHLaunchOptions {
        let pinned = try trustFile(for: connection.id, endpoint: endpoint)
        let helper = try selectedHelper ?? self.helper()
        let proxy = try AppNetworkProxy.sshRoute(helper: helper, broker: broker)
        return SSHLaunchOptions(knownHosts: FileManager.default.fileExists(atPath: pinned.path) ? pinned : nil,
                                acceptNewHostThroughAskPass: true, askPassExecutable: helper, askPassSocket: broker.socket,
                                resolvedEndpoint: endpoint, proxy: proxy)
    }

    private static func helper() throws -> URL {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/SugarBarnAskPass")
        let sibling = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("SugarBarnAskPass")
        guard let executable = [bundled, sibling].compactMap({ $0 }).first(where: {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }) else { throw FileProblem("应用包缺少 SSH 认证组件。") }
        return executable
    }
}
