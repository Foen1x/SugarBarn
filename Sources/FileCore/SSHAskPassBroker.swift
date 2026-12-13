import Darwin
import Foundation

public struct SSHHostChallenge: Identifiable, Equatable, Sendable {
    public var id: String { host + " " + fingerprint }
    public let host: String
    public let fingerprint: String

    static func parse(_ prompt: String) -> Self? {
        let lines = prompt.split(whereSeparator: \.isNewline)
        guard let hostLine = lines.first(where: { $0.hasPrefix("The authenticity of host '") }),
              let end = hostLine.range(of: "' can't be established"),
              let key = lines.flatMap({ $0.split(whereSeparator: \.isWhitespace) })
                .first(where: { $0.hasPrefix("SHA256:") }) else { return nil }
        let host = String(hostLine[..<end.lowerBound].dropFirst("The authenticity of host '".count))
        let fingerprint = key.hasSuffix(".") ? String(key.dropLast()) : String(key)
        guard !host.isEmpty, fingerprint.count > 16 else { return nil }
        return Self(host: host, fingerprint: fingerprint)
    }
}

public final class SSHAskPassBroker: @unchecked Sendable {
    private let listener: DispatchSourceRead
    private let directory: URL
    private let lock = NSLock()
    private let approval: SSHHostChallenge?
    private let target: SSHResolvedEndpoint
    private let password: String?
    private let keyPath: String?
    private let keyPassphrase: String?
    private var hostQuestion: SSHHostChallenge?
    private var proxyCredentials: (token: String, password: String)?
    public let socket: String

    public var challenge: SSHHostChallenge? { lock.withLock { hostQuestion } }

    public init(endpoint: SSHResolvedEndpoint, password: String?, keyPath: String? = nil, keyPassphrase: String? = nil,
                approval: SSHHostChallenge? = nil) throws {
        self.approval = approval
        target = endpoint
        self.password = password
        self.keyPath = keyPath
        self.keyPassphrase = keyPassphrase
        directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("Macosplorer-ssh-\(UUID().uuidString)", isDirectory: true)
        socket = directory.appendingPathComponent("askpass").path
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw FileProblem("无法打开 SSH 认证通道。")
        }
        do {
            try Self.withAddress(socket) { pointer, length in
                guard bind(fd, pointer, length) == 0, listen(fd, 4) == 0,
                      fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw FileProblem("无法启用 SSH 认证通道。") }
            }
        } catch {
            close(fd)
            try? FileManager.default.removeItem(at: directory)
            throw error
        }

        let directory = directory
        let queue = DispatchQueue(label: "com.macosplorer.askpass")
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        listener.setEventHandler { [weak self] in self?.handleRequest(on: fd) }
        listener.setCancelHandler {
            close(fd)
            try? FileManager.default.removeItem(at: directory)
        }
        listener.resume()
    }

    deinit { listener.cancel() }

    public func setProxyPassword(_ password: String) -> String {
        let token = UUID().uuidString
        lock.withLock { proxyCredentials = (token, password) }
        return token
    }

    public static func ask(at path: String, prompt: String) throws -> Data {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FileProblem("无法打开 SSH 认证通道。") }
        defer { close(fd) }
        Self.configureTimeout(fd)
        try withAddress(path) { address, length in
            guard Darwin.connect(fd, address, length) == 0 else { throw FileProblem("SSH 认证请求已结束。") }
        }
        try write(Data(prompt.utf8), to: fd)
        shutdown(fd, SHUT_WR)
        return try read(from: fd)
    }

    private func handleRequest(on listener: Int32) {
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return }
        defer { close(fd) }
        Self.configureTimeout(fd)
        guard let data = try? Self.read(from: fd), let prompt = String(data: data, encoding: .utf8) else { return }
        if let secret = lock.withLock({ proxyCredentials.flatMap { $0.token == prompt ? $0.password : nil } }) {
            try? Self.write(Data(secret.utf8), to: fd)
            return
        }
        if let challenge = SSHHostChallenge.parse(prompt) {
            lock.withLock { hostQuestion = challenge }
            if approval == challenge { try? Self.write(Data("yes".utf8), to: fd) }
            return
        }
        let question = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret: String?
        if question == "\(target.account)@\(target.host)'s password:" { secret = password }
        else if let keyPath, question == "Enter passphrase for key '\(keyPath)':" { secret = keyPassphrase }
        else { secret = nil }
        if let secret, !secret.contains(where: \.isNewline) { try? Self.write(Data(secret.utf8), to: fd) }
    }

    private static func withAddress<T>(_ path: String, body: (UnsafePointer<sockaddr>, socklen_t) throws -> T) throws -> T {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path), !bytes.contains(0) else {
            throw FileProblem("SSH 认证通道路径过长。")
        }
        address.sun_family = sa_family_t(AF_UNIX)
        let length = MemoryLayout<sa_family_t>.size + MemoryLayout<UInt8>.size + bytes.count + 1
        address.sun_len = UInt8(length)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() { buffer[index] = byte }
        }
        return try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try body($0, socklen_t(length))
            }
        }
    }

    private static func configureTimeout(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    }

    private static func read(from fd: Int32) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while result.count < 16_384 {
            let bytes = Darwin.read(fd, &buffer, buffer.count)
            if bytes == 0 { return result }
            if bytes < 0 && errno == EINTR { continue }
            guard bytes > 0 else { throw FileProblem("SSH 认证通道关闭。") }
            result.append(contentsOf: buffer.prefix(bytes))
        }
        throw FileProblem("SSH 认证请求过长。")
    }

    private static func write(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let bytes = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if bytes < 0 && errno == EINTR { continue }
                guard bytes > 0 else { throw FileProblem("SSH 认证通道关闭。") }
                offset += bytes
            }
        }
    }
}
