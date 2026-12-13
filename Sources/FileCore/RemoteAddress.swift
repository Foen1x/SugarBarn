import Foundation

public struct RemoteAddress: Equatable, Sendable {
    public let host: String
    public let account: String?
    public let port: Int?
    public let path: RemotePath

    public init(_ input: String) throws {
        if input.lowercased().hasPrefix("sftp://") || input.lowercased().hasPrefix("scp://") {
            guard let uri = URLComponents(string: input), let host = uri.host, !host.isEmpty,
                  uri.password == nil, uri.query == nil, uri.fragment == nil,
                  uri.port.map({ (1...65535).contains($0) }) != false else {
                throw FileProblem("请输入包含主机和远程绝对路径的 SFTP 或 SCP 地址。")
            }
            self.host = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            account = uri.user
            port = uri.port ?? 22
            path = try RemotePath(uri.path.isEmpty ? "/" : uri.path)
            return
        }
        guard let split = input.range(of: ":/"), split.lowerBound != input.startIndex else {
            throw FileProblem("请输入形如 studio:/项目 或 sftp://账号@主机:端口/项目 的地址。")
        }
        let address = input[..<split.lowerBound].split(separator: "@", omittingEmptySubsequences: false)
        guard address.count <= 2, let host = address.last, !host.isEmpty,
              address.allSatisfy({ !$0.contains(where: \.isWhitespace) && !$0.contains("/") }) else {
            throw FileProblem("SCP 地址的主机或账号无效。")
        }
        self.host = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : String(host)
        account = address.count == 2 ? String(address[0]) : nil
        port = nil
        path = try RemotePath(String(input[input.index(after: split.lowerBound)...]))
    }

    public func matches(connection: SSHConnection, endpoint: SSHResolvedEndpoint) -> Bool {
        let matchesHost = host.caseInsensitiveCompare(endpoint.host) == .orderedSame ||
            connection.source == .openSSH && host.caseInsensitiveCompare(connection.alias) == .orderedSame
        return matchesHost && (account == nil || account == endpoint.account) && (port == nil || port == endpoint.port)
    }

    public static func url(scheme: String, endpoint: SSHResolvedEndpoint, path: RemotePath) -> String? {
        url(scheme: scheme, host: endpoint.host, port: endpoint.port, account: endpoint.account, path: path)
    }

    public static func url(scheme: String, host: String, port: Int, account: String, path: RemotePath) -> String? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host.contains(":") ? "[\(host)]" : host
        components.port = port
        components.user = account
        components.path = path.absolute
        return components.string
    }
}
