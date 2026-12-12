import CryptoKit
import Darwin
import Foundation

public enum SFTPFileTransfer {
    public struct Verification: Codable, Equatable, Sendable {
        public let size: UInt64
        public let sha256: Data
        public let resumedAt: UInt64

        public var hexDigest: String { sha256.map { String(format: "%02x", $0) }.joined() }
    }

    private static let block = 32_768

    public static func upload(_ source: URL, expected: FileIdentity, to staging: RemotePath, on server: SFTPClient,
                              allowResume: Bool, cancel: CancellationFlag,
                              progress: (UInt64) -> Void = { _ in }) throws -> Verification {
        let input = try DirectoryComparison.openRegularFile(source, expected: expected)
        defer { try? input.close() }
        let size = UInt64(expected.size)
        let length = try remoteAttributes(staging, on: server, cancel: cancel)
        if let length, !length.regularFile { throw FileProblem("远程暂存路径已被其他项目占用。") }
        var offset: UInt64 = 0
        if allowResume, let count = length?.size, count <= size,
           try matches(staging, on: server, local: input, count: count, cancel: cancel) {
            offset = count
        } else if length != nil {
            try server.removeFile(staging, cancel: cancel)
        }
        let resumed = offset
        let output = try server.open(staging, mode: offset > 0 || length?.size == 0 && allowResume ? .resume : .createExclusive,
                                     cancel: cancel)
        var closed = false
        defer { if !closed { try? server.close(output, cancel: CancellationFlag()) } }
        try input.seek(toOffset: offset)
        progress(offset)
        while offset < size {
            try cancel.check()
            let count = Int(min(UInt64(block), size - offset))
            guard let data = try input.read(upToCount: count), data.count == count else {
                throw FileProblem("上传期间来源已变化，请重试。")
            }
            try server.write(data, to: output, offset: offset, cancel: cancel)
            offset += UInt64(data.count)
            progress(offset)
        }
        try server.close(output, flush: true, cancel: cancel)
        closed = true
        let localHash = try FileChecksum.sha256(source, expected: expected, cancel: cancel)
        let remoteHash = try digest(staging, on: server, count: size, cancel: cancel)
        guard localHash == remoteHash else { throw FileProblem("远程暂存文件与来源的校验和不同。") }
        return Verification(size: size, sha256: localHash, resumedAt: resumed)
    }

    public static func download(_ source: RemotePath, expected: RemoteFileAttributes, to staging: URL, from server: SFTPClient,
                                allowResume: Bool, cancel: CancellationFlag,
                                progress: (UInt64) -> Void = { _ in }) throws -> Verification {
        guard expected.regularFile, let size = expected.size,
              try server.attributes(of: source, cancel: cancel) == expected else {
            throw FileProblem("远程来源已变更或无法按普通文件下载。")
        }
        let descriptor = staging.withUnsafeFileSystemRepresentation { path in
            open(path!, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0o600)
        }
        guard descriptor >= 0 else { throw posixError(errno, staging) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & UInt16(S_IFMT) == UInt16(S_IFREG), info.st_nlink == 1 else {
            throw FileProblem("本机暂存路径已被其他项目占用。")
        }
        var offset: UInt64 = 0
        if allowResume, let partial = UInt64(exactly: info.st_size), partial <= size,
           try matches(source, on: server, local: file, count: partial, cancel: cancel) {
            offset = partial
        } else { try file.truncate(atOffset: 0) }

        let resumed = offset
        let handle = try server.open(source, mode: .read, cancel: cancel)
        defer { try? server.close(handle, cancel: CancellationFlag()) }
        try file.seek(toOffset: offset)
        progress(offset)
        while offset < size {
            try cancel.check()
            let count = Int(min(UInt64(block), size - offset))
            let data = try server.read(handle, offset: offset, count: count, cancel: cancel)
            guard !data.isEmpty else { throw FileProblem("下载期间远程来源已变化。") }
            try file.write(contentsOf: data)
            offset += UInt64(data.count)
            progress(offset)
        }
        try file.synchronize()
        guard try server.attributes(of: source, cancel: cancel) == expected else {
            throw FileProblem("下载期间远程来源已变化，请重试。")
        }
        let remoteHash = try digest(source, on: server, count: size, cancel: cancel)
        let local = try FileIdentity(staging)
        guard local.device == info.st_dev, local.inode == info.st_ino, local.size == Int64(exactly: size),
              try FileChecksum.sha256(staging, expected: local, cancel: cancel) == remoteHash else {
            throw FileProblem("本机暂存文件与远程来源的校验和不同。")
        }
        return Verification(size: size, sha256: remoteHash, resumedAt: resumed)
    }

    public static func remoteAttributes(_ path: RemotePath, on server: SFTPClient,
                                        cancel: CancellationFlag) throws -> RemoteFileAttributes? {
        do { return try server.attributes(of: path, cancel: cancel) }
        catch let failure as SFTPStatus where failure.code == 2 { return nil }
    }

    public static func digest(_ path: RemotePath, on server: SFTPClient, count: UInt64,
                              cancel: CancellationFlag) throws -> Data {
        let handle = try server.open(path, mode: .read, cancel: cancel)
        defer { try? server.close(handle, cancel: CancellationFlag()) }
        var offset: UInt64 = 0
        var hash = SHA256()
        while offset < count {
            let data = try server.read(handle, offset: offset, count: Int(min(UInt64(block), count - offset)), cancel: cancel)
            guard !data.isEmpty else { throw FileProblem("远程文件在校验期间缩短。") }
            hash.update(data: data)
            offset += UInt64(data.count)
        }
        guard try server.read(handle, offset: offset, count: 1, cancel: cancel).isEmpty else {
            throw FileProblem("远程文件在校验期间增长。")
        }
        return Data(hash.finalize())
    }

    private static func matches(_ path: RemotePath, on server: SFTPClient, local: FileHandle,
                                count: UInt64, cancel: CancellationFlag) throws -> Bool {
        if count == 0 { return true }
        let handle = try server.open(path, mode: .read, cancel: cancel)
        defer { try? server.close(handle, cancel: CancellationFlag()) }
        try local.seek(toOffset: 0)
        var offset: UInt64 = 0
        while offset < count {
            let data = try server.read(handle, offset: offset, count: Int(min(UInt64(block), count - offset)), cancel: cancel)
            guard !data.isEmpty, try local.read(upToCount: data.count) == data else { return false }
            offset += UInt64(data.count)
        }
        return true
    }
}
