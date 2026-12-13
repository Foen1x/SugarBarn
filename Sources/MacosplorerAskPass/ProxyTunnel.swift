import Darwin
import FileCore
import Foundation
import Network

final class ProxyTunnel: @unchecked Sendable {
    private let connection: NWConnection
    private let settings: NetworkProxySettings
    private let password: String?
    private let targetHost: NWEndpoint.Host
    private let targetPort: NWEndpoint.Port
    private let queue = DispatchQueue(label: "com.macosplorer.proxy")
    private let completion = DispatchSemaphore(value: 0)
    private var status: Int32?
    private var connected = false

    init(settings: NetworkProxySettings, password: String?, target: String, port: Int) throws {
        _ = try settings.configuration(password: password)
        let proxy = try NetworkProxySettings.endpoint(host: settings.host, port: settings.port)
        guard case .hostPort(let host, let targetPort) = try NetworkProxySettings.endpoint(host: target, port: port) else {
            throw FileProblem("代理目标地址无效。")
        }
        self.settings = settings
        self.password = password
        targetHost = host
        self.targetPort = targetPort
        connection = NWConnection(to: proxy, using: .tcp)
    }

    func run() -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                Task { await self.establishTunnel() }
            case .failed(let error), .waiting(let error): finish(error)
            default: break
            }
        }
        queue.asyncAfter(deadline: .now() + 10) {
            if !self.connected { self.finish(FileProblem("代理连接超时。")) }
        }
        connection.start(queue: queue)
        completion.wait()
        return status ?? 1
    }

    private func establishTunnel() async {
        do {
            switch settings.kind {
            case .http: try await connectHTTP()
            case .socks5: try await connectSOCKS()
            }
            queue.async {
                guard self.status == nil else { return }
                self.connected = true
                self.receive()
                DispatchQueue.global(qos: .userInitiated).async { self.forwardInput() }
            }
        } catch {
            queue.async { self.finish(error) }
        }
    }

    private func connectHTTP() async throws {
        let name: String
        if case .ipv6(let address) = targetHost { name = "[\(address)]" } else { name = "\(targetHost)" }
        let authority = "\(name):\(targetPort.rawValue)"
        var message = "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n"
        if let password {
            let credential = Data("\(settings.username):\(password)".utf8).base64EncodedString()
            message += "Proxy-Authorization: Basic \(credential)\r\n"
        }
        try await sendHandshake(Data((message + "\r\n").utf8))

        var header = Data()
        let terminator = Data([13, 10, 13, 10])
        while header.count < 16_384 {
            header.append(try await readHandshake(1))
            if header.suffix(4) == terminator {
                let statusLine = String(decoding: header, as: UTF8.self).split(whereSeparator: \.isNewline).first
                let fields = statusLine?.split(separator: " ")
                guard let fields, fields.count >= 2, fields[0].hasPrefix("HTTP/"), let code = Int(fields[1]) else {
                    throw FileProblem("HTTP 代理返回了无效响应。")
                }
                guard (200..<300).contains(code) else { throw FileProblem("HTTP 代理拒绝连接（HTTP \(code)）。") }
                return
            }
        }
        throw FileProblem("HTTP 代理响应头超过长度限制。")
    }

    private func connectSOCKS() async throws {
        let method: UInt8 = password == nil ? 0 : 2
        try await sendHandshake(Data([5, 1, method]))
        guard try await readHandshake(2) == Data([5, method]) else {
            throw FileProblem("SOCKS5 代理不支持所选认证方式。")
        }
        if let password {
            let user = Array(settings.username.utf8)
            let secret = Array(password.utf8)
            try await sendHandshake(Data([1, UInt8(user.count)] + user + [UInt8(secret.count)] + secret))
            guard try await readHandshake(2) == Data([1, 0]) else { throw FileProblem("SOCKS5 代理认证失败。") }
        }

        var command = Data([5, 1, 0])
        switch targetHost {
        case .ipv4(let address): command.append(1); command.append(address.rawValue)
        case .ipv6(let address): command.append(4); command.append(address.rawValue)
        case .name(let host, _):
            command.append(contentsOf: [3, UInt8(host.utf8.count)])
            command.append(contentsOf: host.utf8)
        @unknown default: throw FileProblem("SOCKS5 代理目标地址无效。")
        }
        let port = targetPort.rawValue
        command.append(contentsOf: [UInt8(port >> 8), UInt8(truncatingIfNeeded: port)])
        try await sendHandshake(command)

        let response = Array(try await readHandshake(4))
        guard response[0] == 5, response[2] == 0 else { throw FileProblem("SOCKS5 代理返回了无效响应。") }
        guard response[1] == 0 else { throw FileProblem("SOCKS5 代理拒绝连接（状态 \(response[1])）。") }
        let addressSize: Int
        switch response[3] {
        case 1: addressSize = 4
        case 3: addressSize = Int(try await readHandshake(1)[0])
        case 4: addressSize = 16
        default: throw FileProblem("SOCKS5 代理返回了未知地址类型。")
        }
        _ = try await readHandshake(addressSize + 2)
    }

    private func sendHandshake(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { result.resume(throwing: error) } else { result.resume() }
            })
        }
    }

    private func readHandshake(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { result.resume(throwing: error) }
                else if let data, data.count == count { result.resume(returning: data) }
                else { result.resume(throwing: FileProblem("代理在握手完成前关闭了连接。")) }
            }
        }
    }

    private func forwardInput() {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                queue.async { self.finish(error) }
                return
            }
            if count == 0 {
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { error in
                                    if let error { self.finish(error) }
                                })
                return
            }
            let sent = DispatchSemaphore(value: 0)
            connection.send(content: Data(buffer.prefix(count)), completion: .contentProcessed { error in
                if let error { self.finish(error) }
                sent.signal()
            })
            sent.wait()
            if queue.sync(execute: { status != nil }) { return }
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, eof, error in
            if let error { self.finish(error); return }
            do {
                if let data, !data.isEmpty { try FileHandle.standardOutput.write(contentsOf: data) }
                if eof { self.finish(nil) } else { self.receive() }
            } catch { self.finish(error) }
        }
    }

    // Connection callbacks and finish run on the same serial queue.
    private func finish(_ error: Error?) {
        guard status == nil else { return }
        if let error {
            FileHandle.standardError.write(Data(("代理连接失败 · " + error.localizedDescription + "\n").utf8))
        }
        status = error == nil ? 0 : 1
        connection.cancel()
        completion.signal()
    }
}
