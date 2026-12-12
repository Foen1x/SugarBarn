import Foundation

public struct SSHConnection: Identifiable, Codable, Equatable, Sendable {
    public enum Source: String, CaseIterable, Identifiable, Codable, Sendable {
        case openSSH = "OpenSSH Host 别名"
        case direct = "手动输入"
        public var id: Self { self }
    }

    public enum Authentication: String, CaseIterable, Identifiable, Codable, Sendable {
        case automatic = "SSH agent 或默认密钥"
        case key = "指定密钥"
        case password = "密码"
        public var id: Self { self }
    }

    public var id: UUID
    public var name: String
    public var source: Source
    public var alias: String
    public var host: String
    public var port: Int
    public var account: String
    public var authentication: Authentication
    public var identityFile: URL?
    public var credentialID: UUID?
    public var credentialEndpoint: SSHPeer?
    public var permitsLegacySCP: Bool

    public init(id: UUID = UUID(), name: String = "", source: Source = .openSSH, alias: String = "", host: String = "",
                port: Int = 22, account: String = "", authentication: Authentication = .automatic,
                identityFile: URL? = nil, credentialID: UUID? = nil, permitsLegacySCP: Bool = false) {
        self.id = id
        self.name = name
        self.source = source
        self.alias = alias
        self.host = host
        self.port = port
        self.account = account
        self.authentication = authentication
        self.identityFile = identityFile
        self.credentialID = credentialID
        credentialEndpoint = nil
        self.permitsLegacySCP = permitsLegacySCP
    }

    public func normalized() throws -> Self {
        var connection = self
        connection.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        connection.alias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        connection.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        connection.account = account.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = try connection.destination()
        if connection.name.isEmpty { connection.name = destination }
        return connection
    }

    func destination() throws -> String {
        switch source {
        case .openSSH:
            guard Self.validToken(alias, punctuation: "._-") else { throw FileProblem("请输入有效的 OpenSSH Host 别名。") }
            return alias
        case .direct:
            guard Self.validToken(host, punctuation: "._-:%"), Self.validToken(account, punctuation: "._-"),
                  (1...65535).contains(port) else { throw FileProblem("请输入有效的主机、账号和端口。") }
            return host
        }
    }

    func arguments(configurationFile: URL? = nil) throws -> [String] {
        _ = try destination()
        var args: [String] = []
        if source == .direct {
            args += ["-F", "/dev/null", "-o", "User=" + account, "-o", "Port=" + String(port)]
        } else if let configurationFile {
            args += ["-F", configurationFile.path]
        }
        switch authentication {
        case .automatic: break
        case .key:
            guard let identityFile, identityFile.isFileURL else { throw FileProblem("请选择 SSH 私钥。") }
            args += ["-i", identityFile.path, "-o", "IdentitiesOnly=yes"]
        case .password:
            args += ["-o", "PreferredAuthentications=password", "-o", "PubkeyAuthentication=no"]
        }
        return args
    }

    public func resolve(configurationFile: URL? = nil, cancel: CancellationFlag) throws -> SSHResolvedEndpoint {
        let target = try destination()
        let result = try CommandExecution.run(OpenSSH.executable, arguments: ["-G"] + arguments(configurationFile: configurationFile) + ["--", target],
                                              environment: OpenSSH.environment, timeout: 8, cancel: cancel)
        guard result.code == 0 else {
            throw FileProblem(OpenSSH.diagnostic(result.error, fallback: "无法读取 OpenSSH 有效配置。"))
        }
        return try SSHResolvedEndpoint.parse(result.output)
    }

    private static func validToken(_ token: String, punctuation: String) -> Bool {
        guard !token.isEmpty, !token.hasPrefix("-") else { return false }
        return token.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || punctuation.utf8.contains(byte)
        }
    }
}

public struct SSHResolvedEndpoint: Equatable, Sendable {
    public let host: String
    public let port: Int
    public let account: String
    public let proxyJump: String?
    public let identityFiles: [String]
    public let hostKeyAlias: String?

    public var label: String { "\(account)@\(host):\(port)" }
    public var peer: SSHPeer { SSHPeer(host: host.lowercased(), port: port, account: account,
                                      proxyJump: proxyJump, hostKeyAlias: hostKeyAlias) }

    static func parse(_ data: Data) throws -> Self {
        var fields: [String: [String]] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let pieces = line.split(separator: " ", maxSplits: 1).map(String.init)
            if pieces.count == 2 { fields[pieces[0], default: []].append(pieces[1]) }
        }
        func value(_ key: String) -> String? {
            fields[key]?.first.flatMap { $0 == "none" ? nil : $0 }
        }
        guard let host = value("hostname"), let account = value("user"), let port = value("port").flatMap(Int.init),
              (1...65535).contains(port) else { throw FileProblem("OpenSSH 未返回完整的主机、端口和账号。") }
        return Self(host: host, port: port, account: account, proxyJump: value("proxyjump"),
                    identityFiles: fields["identityfile"] ?? [], hostKeyAlias: value("hostkeyalias"))
    }
}

public struct SSHPeer: Equatable, Hashable, Codable, Sendable {
    public let host: String
    public let port: Int
    public let account: String
    public let proxyJump: String?
    public let hostKeyAlias: String?
}

public struct RemotePath: Hashable, Codable, Sendable, CustomStringConvertible {
    public let absolute: String
    public var description: String { absolute }
    public var components: [String] { absolute.split(separator: "/").map(String.init) }
    public var name: String { components.last ?? "/" }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.absolute.utf8.elementsEqual(rhs.absolute.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(Array(absolute.utf8))
    }

    public init(_ absolute: String) throws {
        guard absolute.hasPrefix("/"), !absolute.utf8.contains(0) else { throw FileProblem("请输入远程绝对路径。") }
        var components: [String] = []
        for component in absolute.split(separator: "/") {
            switch component {
            case ".": continue
            case "..":
                if !components.isEmpty { components.removeLast() }
            default: components.append(String(component))
            }
        }
        self.absolute = "/" + components.joined(separator: "/")
    }

    public init(from decoder: any Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(absolute)
    }

    public func appending(_ component: String) throws -> Self {
        _ = try FileOperations.validatedName(component)
        return try Self(absolute + "/" + component)
    }

    public func relative(to root: Self) -> [String]? {
        let components = components
        let prefix = root.components
        return components.starts(with: prefix, by: { $0.utf8.elementsEqual($1.utf8) })
            ? Array(components.dropFirst(prefix.count)) : nil
    }

    public func parent() -> Self? {
        guard absolute != "/" else { return nil }
        return try? Self("/" + components.dropLast().joined(separator: "/"))
    }
}

enum OpenSSH {
    static let executable = URL(fileURLWithPath: "/usr/bin/ssh")
    static var environment: [String: String] {
        var vars = ProcessInfo.processInfo.environment
        vars["LC_ALL"] = "C"
        vars["SSH_ASKPASS_REQUIRE"] = "never"
        return vars
    }

    static func diagnostic(_ data: Data, fallback: String) -> String {
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? fallback : String(text.suffix(2500))
    }
}
