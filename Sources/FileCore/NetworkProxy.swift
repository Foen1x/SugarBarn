import Foundation
import Network

public struct NetworkProxySettings: Codable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Identifiable, Codable, Sendable {
        case http = "HTTP CONNECT"
        case socks5 = "SOCKS5"

        public var id: Self { self }
    }

    public var enabled: Bool
    public var kind: Kind
    public var host: String
    public var port: Int
    public var username: String

    public init(enabled: Bool = false, kind: Kind = .http, host: String = "", port: Int = 8080, username: String = "") {
        self.enabled = enabled
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
    }

    public func configuration(password: String?) throws -> ProxyConfiguration {
        let endpoint = try Self.endpoint(host: host, port: port)
        var proxy = kind == .http ? ProxyConfiguration(httpCONNECTProxy: endpoint) : ProxyConfiguration(socksv5Proxy: endpoint)
        proxy.allowFailover = false
        if !username.isEmpty {
            guard let password, !password.isEmpty else { throw FileProblem("请填写代理密码。") }
            switch kind {
            case .http:
                guard !username.contains(":"), !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      !password.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw FileProblem("HTTP 代理用户名或密码包含无效字符。")
                }
            case .socks5:
                guard username.utf8.count <= 255, password.utf8.count <= 255,
                      !username.utf8.contains(0), !password.utf8.contains(0) else {
                    throw FileProblem("SOCKS5 代理认证字段最多为 255 字节。")
                }
            }
            proxy.applyCredential(username: username, password: password)
        }
        return proxy
    }

    public static func endpoint(host: String, port: Int) throws -> NWEndpoint {
        let address = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard let number = UInt16(exactly: port), number != 0,
              let networkPort = NWEndpoint.Port(rawValue: number), !address.isEmpty,
              address.utf8.count <= 253,
              address.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || "._-:".utf8.contains($0)
              }),
              !address.hasPrefix("-"),
              !address.contains(":") || IPv6Address(address) != nil else {
            throw FileProblem("请输入有效的代理主机名或 IP 地址，以及 1 到 65535 的端口。")
        }
        return .hostPort(host: NWEndpoint.Host(address), port: networkPort)
    }
}

public struct SSHProxyRoute: Sendable {
    public let helper: URL
    public let settings: NetworkProxySettings
    public let credentialToken: String?

    public init(helper: URL, settings: NetworkProxySettings, credentialToken: String?) {
        self.helper = helper
        self.settings = settings
        self.credentialToken = credentialToken
    }

    func command(endpoint: SSHResolvedEndpoint) throws -> String {
        _ = try NetworkProxySettings.endpoint(host: endpoint.host, port: endpoint.port)
        let settingsData = try JSONEncoder().encode(settings).base64EncodedString()
        let command = [helper.path, "--proxy-connect", settingsData, endpoint.host, String(endpoint.port), credentialToken ?? ""]
        // OpenSSH expands percent tokens before invoking the user's shell.
        return command.map { TerminalQuoting.word($0.replacingOccurrences(of: "%", with: "%%")) }.joined(separator: " ")
    }
}
