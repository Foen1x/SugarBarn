import Darwin
import Foundation

public struct RemoteFileAttributes: Codable, Equatable, Sendable {
    public let size: UInt64?
    public let permissions: UInt32?
    public let modified: Date?

    public var directory: Bool { permissions.map { $0 & UInt32(S_IFMT) == UInt32(S_IFDIR) } == true }
    public var regularFile: Bool { permissions.map { $0 & UInt32(S_IFMT) == UInt32(S_IFREG) } == true }
    public var symbolicLink: Bool { permissions.map { $0 & UInt32(S_IFMT) == UInt32(S_IFLNK) } == true }
}

public struct RemoteDirectoryEntry: Identifiable, Codable, Equatable, Sendable {
    public let path: RemotePath
    public let attributes: RemoteFileAttributes
    public var name: String { path.name }
    public var id: RemotePath { path }
}

public struct SFTPStatus: LocalizedError, Equatable, Sendable {
    public let code: UInt32
    public let detail: String

    public var errorDescription: String? {
        switch code {
        case 1: "已到达文件末尾"
        case 2: "目录或文件不存在"
        case 3: "无访问权限"
        case 8: "服务器不支持此操作"
        default: detail.isEmpty ? "SFTP 操作失败（\(code)）" : detail
        }
    }
}

public struct SFTPConnectionInterrupted: LocalizedError, Sendable {
    let detail: String

    public var errorDescription: String? {
        detail.isEmpty ? "SFTP 连接已中断。" : "SFTP 连接已中断 · " + detail
    }
}

private struct SFTPMessage {
    private(set) var data = Data()
    private var cursor = 0
    var remaining: Int { data.count - cursor }

    init(_ data: Data = Data()) { self.data = data }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw FileProblem("远程服务器返回了不完整的 SFTP 消息。") }
        defer { cursor += count }
        return data.subdata(in: cursor..<cursor + count)
    }

    mutating func byte() throws -> UInt8 {
        guard cursor < data.count else { throw FileProblem("远程服务器返回了空的 SFTP 消息。") }
        defer { cursor += 1 }
        return data[cursor]
    }

    mutating func int32() throws -> UInt32 { try integer(UInt32.self) }
    mutating func int64() throws -> UInt64 { try integer(UInt64.self) }

    private mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        try bytes(MemoryLayout<T>.size).reduce(T.zero) { ($0 << 8) | T($1) }
    }

    mutating func string() throws -> Data { try bytes(Int(int32())) }

    mutating func text() throws -> String {
        guard let result = try String(data: string(), encoding: .utf8) else {
            throw FileProblem("服务器返回了无法解释的 UTF-8 路径或文字。")
        }
        return result
    }

    mutating func attributes() throws -> RemoteFileAttributes {
        let flags = try int32()
        let size = flags & 1 != 0 ? try int64() : nil
        if flags & 2 != 0 { _ = try int32(); _ = try int32() }
        let permissions = flags & 4 != 0 ? try int32() : nil
        var date: Date?
        if flags & 8 != 0 {
            _ = try int32()
            date = try Date(timeIntervalSince1970: Double(int32()))
        }
        if flags & 0x80000000 != 0 {
            let fields = try int32()
            guard fields <= remaining / 8 else { throw FileProblem("服务器返回了无效的属性数。") }
            for _ in 0..<fields { _ = try string(); _ = try string() }
        }
        return RemoteFileAttributes(size: size, permissions: permissions, modified: date)
    }

    mutating func add(_ byte: UInt8) { data.append(byte) }

    mutating func add<T: FixedWidthInteger>(_ number: T) {
        var value = number.bigEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }

    mutating func add(_ string: Data) {
        add(UInt32(string.count))
        data.append(string)
    }

    mutating func add(_ text: String) { add(Data(text.utf8)) }
}

public final class SFTPClient: @unchecked Sendable {
    public struct Handle: Sendable { fileprivate let data: Data }
    public enum OpenMode: Sendable { case read, createExclusive, resume }
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors: URL
    private let logDirectory: URL
    private let lock = NSLock()
    private let healthLock = NSLock()
    private var nextID: UInt32 = 0
    private var closed = false
    private var synchronized = true
    private var released = false
    private(set) public var extensions: [String: String] = [:]

    init(arguments: [String], environment: [String: String], cancel: CancellationFlag) throws {
        logDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("Macosplorer-sftp-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        errors = logDirectory.appendingPathComponent("diagnostics")
        do {
            _ = try FileOperations.create(in: logDirectory, name: "diagnostics", isDirectory: false)
            let diagnostics = try FileHandle(forWritingTo: errors)
            defer { try? diagnostics.close() }
            process.executableURL = OpenSSH.executable
            process.arguments = arguments
            process.environment = environment
            process.standardInput = input
            process.standardOutput = output
            process.standardError = diagnostics
            try process.run()
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            let writer = input.fileHandleForWriting.fileDescriptor
            let reader = output.fileHandleForReading.fileDescriptor
            guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0,
                  fcntl(writer, F_SETFL, O_NONBLOCK) == 0, fcntl(reader, F_SETFL, O_NONBLOCK) == 0 else {
                throw FileProblem("无法配置 SFTP 会话。")
            }
            var start = SFTPMessage()
            start.add(UInt8(1))
            start.add(UInt32(3))
            try send(start, cancel: cancel)
            var response = try receive(cancel: cancel)
            guard try response.byte() == 2, try response.int32() == 3 else {
                throw FileProblem("服务器未协商 SFTP 版本 3。")
            }
            while response.remaining > 0 {
                let name = try response.text()
                extensions[name] = try response.text()
            }
        } catch {
            let detail = diagnostic()
            close()
            if error is CancellationError { throw error }
            if detail.contains("subsystem request failed") { throw FileProblem("服务器未开放 SFTP，无法列目录。") }
            throw FileProblem(detail.isEmpty ? error.localizedDescription : detail)
        }
    }

    deinit { close() }

    public func close() {
        healthLock.withLock { released = true }
        lock.withLock {
            guard !closed else { return }
            closed = true
            if process.isRunning { process.terminate() }
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            try? FileManager.default.removeItem(at: logDirectory)
        }
    }

    public func checkDirectory(_ path: RemotePath, cancel: CancellationFlag) throws {
        try lock.withLock {
            var argument = SFTPMessage()
            argument.add(path.absolute)
            var reply = try expect(102, request: 11, fields: argument, cancel: cancel)
            var handle = SFTPMessage()
            handle.add(try reply.string())
            defer { _ = try? request(4, fields: handle, cancel: cancel) }
            do {
                var sample = try expect(104, request: 12, fields: handle, cancel: cancel)
                let count = try sample.int32()
                guard count > 0, count <= sample.remaining / 12 else { throw FileProblem("服务器未返回有效的目录内容。") }
            } catch let status as SFTPStatus where status.code == 1 {
                // An empty directory is readable.
            }
        }
    }

    public func entries(in path: RemotePath, cancel: CancellationFlag) throws -> [RemoteDirectoryEntry] {
        try lock.withLock {
            var argument = SFTPMessage()
            argument.add(path.absolute)
            var opened = try expect(102, request: 11, fields: argument, cancel: cancel)
            let handle = try opened.string()
            var key = SFTPMessage()
            key.add(handle)
            defer { _ = try? request(4, fields: key, cancel: cancel) }
            var entries: [RemoteDirectoryEntry] = []
            var seen = Set<RemotePath>()
            while true {
                do {
                    var packet = try expect(104, request: 12, fields: key, cancel: cancel)
                    let count = try packet.int32()
                    guard count > 0, count <= packet.remaining / 12 else { throw FileProblem("服务器返回了无效的目录项目数。") }
                    for _ in 0..<count {
                        let name = try packet.text()
                        _ = try packet.string()
                        let attributes = try packet.attributes()
                        guard name != ".", name != ".." else { continue }
                        let child = try path.appending(name)
                        if seen.insert(child).inserted {
                            entries.append(RemoteDirectoryEntry(path: child, attributes: attributes))
                        }
                    }
                } catch let failure as SFTPStatus where failure.code == 1 {
                    return entries
                }
            }
        }
    }

    public func attributes(of path: RemotePath, followLinks: Bool = false, cancel: CancellationFlag) throws -> RemoteFileAttributes {
        try lock.withLock {
            var fields = SFTPMessage()
            fields.add(path.absolute)
            var reply = try expect(105, request: followLinks ? 17 : 7, fields: fields, cancel: cancel)
            return try reply.attributes()
        }
    }

    public func createDirectory(_ path: RemotePath, cancel: CancellationFlag) throws {
        try lock.withLock {
            var fields = SFTPMessage()
            fields.add(path.absolute)
            fields.add(UInt32(0))
            _ = try expect(101, request: 14, fields: fields, cancel: cancel)
        }
    }

    public func symbolicLinkDestination(_ path: RemotePath, cancel: CancellationFlag) throws -> String {
        try lock.withLock {
            var fields = SFTPMessage()
            fields.add(path.absolute)
            var reply = try expect(104, request: 19, fields: fields, cancel: cancel)
            guard try reply.int32() == 1 else { throw FileProblem("服务器未返回有效的符号链接目标。") }
            return try reply.text()
        }
    }

    public func open(_ path: RemotePath, mode: OpenMode, cancel: CancellationFlag) throws -> Handle {
        try lock.withLock {
            var fields = SFTPMessage()
            fields.add(path.absolute)
            let flags: UInt32 = switch mode {
            case .read: 0x01
            case .createExclusive: 0x02 | 0x08 | 0x20
            case .resume: 0x02
            }
            fields.add(flags)
            if mode == .createExclusive {
                fields.add(UInt32(4))
                fields.add(UInt32(0o600))
            } else { fields.add(UInt32(0)) }
            var reply = try expect(102, request: 3, fields: fields, cancel: cancel)
            let data = try reply.string()
            guard !data.isEmpty, data.count <= 256 else { throw FileProblem("服务器未提供有效的 SFTP 文件句柄。") }
            return Handle(data: data)
        }
    }

    public func read(_ handle: Handle, offset: UInt64, count: Int, cancel: CancellationFlag) throws -> Data {
        try lock.withLock {
            guard (1...32768).contains(count) else { throw FileProblem("SFTP 读取长度超出范围。") }
            var fields = SFTPMessage()
            fields.add(handle.data)
            fields.add(offset)
            fields.add(UInt32(count))
            do {
                var response = try expect(103, request: 5, fields: fields, cancel: cancel)
                let value = try response.string()
                guard !value.isEmpty, value.count <= count else { throw FileProblem("SFTP 文件数据长度异常。") }
                return value
            } catch let status as SFTPStatus where status.code == 1 { return Data() }
        }
    }

    public func write(_ data: Data, to handle: Handle, offset: UInt64, cancel: CancellationFlag) throws {
        try lock.withLock {
            guard (1...32768).contains(data.count) else { throw FileProblem("SFTP 写入长度超出范围。") }
            var fields = SFTPMessage()
            fields.add(handle.data)
            fields.add(offset)
            fields.add(data)
            _ = try expect(101, request: 6, fields: fields, cancel: cancel)
        }
    }

    public func close(_ handle: Handle, flush: Bool = false, cancel: CancellationFlag) throws {
        try lock.withLock {
            var fields = SFTPMessage()
            fields.add(handle.data)
            if flush, extensions["fsync@openssh.com"] != nil {
                var sync = SFTPMessage()
                sync.add("fsync@openssh.com")
                sync.add(handle.data)
                _ = try expect(101, request: 200, fields: sync, cancel: cancel)
            }
            _ = try expect(101, request: 4, fields: fields, cancel: cancel)
        }
    }

    public var supportsAtomicReplacement: Bool { extensions["posix-rename@openssh.com"] == "1" }
    public var available: Bool { healthLock.withLock { !released && process.isRunning } }

    public func directoryWriteRestriction(_ directory: RemotePath, cancel: CancellationFlag) throws -> String? {
        let item = try attributes(of: directory, followLinks: true, cancel: cancel)
        guard item.directory else { return "目标不是目录" }
        if let mode = item.permissions, mode & 0o222 == 0 { return "服务器目录只读" }
        if extensions["statvfs@openssh.com"] == "2" {
            let readOnly = try lock.withLock {
                var fields = SFTPMessage()
                fields.add("statvfs@openssh.com")
                fields.add(directory.absolute)
                var reply = try expect(201, request: 200, fields: fields, cancel: cancel)
                for _ in 0..<9 { _ = try reply.int64() }
                return try reply.int64() & 1 != 0
            }
            if readOnly { return "服务器文件系统只读" }
        }
        // OPEN with WRITE and without CREAT or TRUNC detects read-only subsystems without writing a file.
        let probe = try directory.appending(".macosplorer-access-\(UUID().uuidString)")
        do {
            let handle = try open(probe, mode: .resume, cancel: cancel)
            try close(handle, cancel: cancel)
        } catch let error as SFTPStatus where error.code == 3 {
            return "服务器拒绝写入"
        } catch is SFTPStatus {
            return nil
        }
        return nil
    }

    public func publish(_ source: RemotePath, as target: RemotePath, replacing: Bool, cancel: CancellationFlag) throws {
        try lock.withLock {
            var fields = SFTPMessage()
            if replacing {
                guard supportsAtomicReplacement else { throw FileProblem("服务器不支持安全替换，请选择保留两份。") }
                fields.add("posix-rename@openssh.com")
            }
            fields.add(source.absolute)
            fields.add(target.absolute)
            _ = try expect(101, request: replacing ? 200 : 18, fields: fields, cancel: cancel)
        }
    }

    public func removeFile(_ path: RemotePath, cancel: CancellationFlag) throws {
        try lock.withLock {
            var fields = SFTPMessage()
            fields.add(path.absolute)
            _ = try expect(101, request: 13, fields: fields, cancel: cancel)
        }
    }

    public func home(cancel: CancellationFlag) throws -> RemotePath {
        try canonical(".", cancel: cancel)
    }

    public func canonical(_ path: RemotePath, cancel: CancellationFlag) throws -> RemotePath {
        try canonical(path.absolute, cancel: cancel)
    }

    private func canonical(_ path: String, cancel: CancellationFlag) throws -> RemotePath {
        try lock.withLock {
            var fields = SFTPMessage()
            fields.add(path)
            var reply = try expect(104, request: 16, fields: fields, cancel: cancel)
            guard try reply.int32() == 1 else { throw FileProblem("远程服务器未返回工作目录。") }
            return try RemotePath(reply.text())
        }
    }

    private func expect(_ kind: UInt8, request action: UInt8, fields: SFTPMessage,
                        cancel: CancellationFlag) throws -> SFTPMessage {
        let (type, response) = try request(action, fields: fields, cancel: cancel)
        guard type == kind else { throw FileProblem("服务器返回了意外的 SFTP 消息。") }
        return response
    }

    @discardableResult
    private func request(_ action: UInt8, fields: SFTPMessage, cancel: CancellationFlag) throws -> (UInt8, SFTPMessage) {
        guard !closed, synchronized else { throw disconnected() }
        try cancel.check()
        nextID &+= 1
        var request = SFTPMessage()
        request.add(action)
        request.add(nextID)
        let message = SFTPMessage(request.data + fields.data)
        // A partial request or reply makes the byte stream unsafe to reuse.
        synchronized = false
        defer { if !synchronized { healthLock.withLock { released = true } } }
        try send(message, cancel: cancel)
        var response = try receive(cancel: cancel)
        let kind = try response.byte()
        guard try response.int32() == nextID else { throw FileProblem("SFTP 响应编号不一致。") }
        synchronized = true
        if kind == 101 {
            let code = try response.int32()
            let text = (try? response.text()) ?? ""
            if code == 6 || code == 7 {
                synchronized = false
                throw SFTPConnectionInterrupted(detail: text)
            }
            if code != 0 { throw SFTPStatus(code: code, detail: text) }
        }
        return (kind, response)
    }

    private func send(_ message: SFTPMessage, cancel: CancellationFlag) throws {
        var header = SFTPMessage()
        header.add(UInt32(message.data.count))
        let packet = header.data + message.data
        let descriptor = input.fileHandleForWriting.fileDescriptor
        let deadline = DispatchTime.now() + .seconds(30)
        try packet.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                try wait(descriptor, for: Int16(POLLOUT), until: deadline, cancel: cancel)
                let count = Darwin.write(descriptor, buffer.baseAddress!.advanced(by: sent), buffer.count - sent)
                if count < 0 && [EAGAIN, EINTR].contains(errno) { continue }
                guard count > 0 else { throw disconnected() }
                sent += count
            }
        }
    }

    private func read(_ count: Int, until deadline: DispatchTime, cancel: CancellationFlag) throws -> Data {
        var buffer = Data(count: count)
        let descriptor = output.fileHandleForReading.fileDescriptor
        try buffer.withUnsafeMutableBytes { bytes in
            var received = 0
            while received < count {
                try wait(descriptor, for: Int16(POLLIN), until: deadline, cancel: cancel)
                let length = Darwin.read(descriptor, bytes.baseAddress!.advanced(by: received), count - received)
                if length < 0 && [EAGAIN, EINTR].contains(errno) { continue }
                guard length > 0 else { throw disconnected() }
                received += length
            }
        }
        return buffer
    }

    private func receive(cancel: CancellationFlag) throws -> SFTPMessage {
        let deadline = DispatchTime.now() + .seconds(30)
        var prefix = try SFTPMessage(read(4, until: deadline, cancel: cancel))
        let length = try prefix.int32()
        guard (1...1024 * 1024).contains(length) else { throw FileProblem("服务器返回了无效的 SFTP 消息长度。") }
        return try SFTPMessage(read(Int(length), until: deadline, cancel: cancel))
    }

    private func wait(_ descriptor: Int32, for events: Int16, until deadline: DispatchTime,
                      cancel: CancellationFlag) throws {
        while true {
            try cancel.check()
            guard DispatchTime.now() < deadline else { throw SFTPConnectionInterrupted(detail: "等待服务器响应超时。") }
            var source = pollfd(fd: descriptor, events: events, revents: 0)
            let result = poll(&source, 1, 150)
            if result == 0 || result < 0 && errno == EINTR { continue }
            if result > 0, source.revents & events != 0 { return }
            throw disconnected()
        }
    }

    private func diagnostic() -> String {
        guard let data = try? Data(contentsOf: errors) else { return "" }
        return OpenSSH.diagnostic(data, fallback: "")
    }

    private func disconnected() -> SFTPConnectionInterrupted {
        SFTPConnectionInterrupted(detail: diagnostic())
    }
}
