import Darwin
import Foundation

public enum SFTPDirectoryTransfer {
    public struct Entry: Codable, Equatable, Sendable {
        public let attributes: RemoteFileAttributes
        public let link: String?
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public let root: RemoteFileAttributes
        public let contents: [String: Entry]
    }

    public struct Verification: Codable, Equatable, Sendable {
        public let snapshot: Snapshot
        public let checksums: [String: Data]
        public let bytes: UInt64
        public let resumedAt: UInt64
    }

    public static func snapshot(_ root: RemotePath, on client: SFTPClient, cancel: CancellationFlag) throws -> Snapshot {
        let attributes = try client.attributes(of: root, cancel: cancel)
        guard attributes.directory else { throw FileProblem("远程来源已不再是目录。") }
        var contents: [String: Entry] = [:]
        var pending = [root]
        let canonicalRoot = try client.canonical(root, cancel: cancel)
        while let directory = pending.popLast() {
            try cancel.check()
            let relativePath = directory.relative(to: root) ?? []
            let canonical = try relativePath.reduce(canonicalRoot) { try $0.appending($1) }
            guard try client.canonical(directory, cancel: cancel) == canonical else {
                throw FileProblem("远程目录路径变成了其他位置 · " + directory.absolute)
            }
            for item in try client.entries(in: directory, cancel: cancel) {
                guard item.path.parent() == directory, let relative = item.path.relative(to: root), !relative.isEmpty else {
                    throw FileProblem("服务器返回了目录范围外的项目。")
                }
                let link: String?
                if item.attributes.symbolicLink {
                    let target = try client.symbolicLinkDestination(item.path, cancel: cancel)
                    guard !target.isEmpty, !target.contains("\0") else { throw FileProblem("符号链接目标无效。") }
                    link = target
                } else {
                    link = nil
                    if item.attributes.directory { pending.append(item.path) }
                    else if !item.attributes.regularFile { throw FileProblem("目录包含无法下载的类型 · " + item.path.absolute) }
                }
                let name = relative.joined(separator: "/")
                guard contents.updateValue(Entry(attributes: item.attributes, link: link), forKey: name) == nil else {
                    throw FileProblem("服务器返回了重复名称 · " + name)
                }
            }
        }
        return Snapshot(root: attributes, contents: contents)
    }

    public static func download(_ source: RemotePath, snapshot expected: Snapshot, to staging: FileReference, on client: SFTPClient,
                                cancel: CancellationFlag, progress: (UInt64) -> Void = { _ in }) throws -> Verification {
        let directory = try staging.resolve()
        let actual = try DirectoryComparison.scan(directory, includePackageContents: true, cancel: cancel)
        for (name, item) in actual {
            guard let saved = expected.contents[name],
                  item.identity.symbolicLink == saved.attributes.symbolicLink,
                  item.isFolder == saved.attributes.directory else {
                throw FileProblem("本机暂存目录中的项目发生变化 · " + name)
            }
        }
        if try directory.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false {
            let folded = expected.contents.keys.map { $0.folding(options: .caseInsensitive, locale: nil) }
            guard Set(folded).count == folded.count else { throw FileProblem("远程目录含本机卷无法同时保留的同名项目。") }
        }
        var checksums: [String: Data] = [:]
        var bytes: UInt64 = 0
        var resumedAt: UInt64 = 0
        for name in expected.contents.keys.sorted() {
            try cancel.check()
            guard let item = expected.contents[name] else { continue }
            let local = directory.appendingPathComponent(name)
            let parent = local.deletingLastPathComponent()
            guard try FileIdentity(parent).directory, parent.resolvingSymlinksInPath().pathComponents
                .starts(with: directory.resolvingSymlinksInPath().pathComponents) else {
                throw FileProblem("本机暂存父目录已变更 · " + name)
            }
            let existing = try FileIdentity.existing(local)
            if item.attributes.directory {
                if existing == nil { _ = try FileOperations.create(in: parent, name: local.lastPathComponent, isDirectory: true) }
                else if existing?.directory != true { throw FileProblem("本机暂存路径已被占用 · " + name) }
            } else if let link = item.link {
                if existing == nil { try FileManager.default.createSymbolicLink(atPath: local.path, withDestinationPath: link) }
                else if try FileManager.default.destinationOfSymbolicLink(atPath: local.path) != link {
                    throw FileProblem("本机暂存符号链接已改变 · " + name)
                }
            } else {
                let remote = try RemotePath(source.absolute + "/" + name)
                let precedingBytes = bytes
                let result = try SFTPFileTransfer.download(remote, expected: item.attributes, to: local, from: client,
                                                           allowResume: true, cancel: cancel) { progress(precedingBytes + $0) }
                bytes += result.size
                resumedAt += result.resumedAt
                checksums[name] = result.sha256
            }
        }
        guard try snapshot(source, on: client, cancel: cancel) == expected else {
            throw FileProblem("远程目录在下载期间已更改，请重试。")
        }
        for (name, digest) in checksums {
            try cancel.check()
            guard let size = expected.contents[name]?.attributes.size,
                  try SFTPFileTransfer.digest(RemotePath(source.absolute + "/" + name), on: client, count: size, cancel: cancel) == digest else {
                throw FileProblem("远程文件在目录验证期间已更改 · " + name)
            }
        }
        let verification = Verification(snapshot: expected, checksums: checksums, bytes: bytes, resumedAt: resumedAt)
        try staging.verify(directory)
        try verifyLocal(directory, against: verification, cancel: cancel)
        return verification
    }

    public static func applyLocalMetadata(_ directory: URL, against verification: Verification, cancel: CancellationFlag) throws {
        let expected = verification.snapshot.contents
        for (name, entry) in expected.sorted(by: { $0.key > $1.key }) where !entry.attributes.symbolicLink {
            try cancel.check()
            let file = directory.appendingPathComponent(name)
            if entry.attributes.regularFile, let mode = entry.attributes.permissions, mode & 0o111 != 0 {
                let identity = try FileIdentity(file)
                let handle = try DirectoryComparison.openRegularFile(file, expected: identity)
                defer { try? handle.close() }
                guard fchmod(handle.fileDescriptor, 0o700) == 0 else { throw posixError(errno, file) }
            }
            if let modified = entry.attributes.modified {
                try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
            }
        }
        if let modified = verification.snapshot.root.modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: directory.path)
        }
    }

    public static func verifyLocal(_ directory: URL, against verification: Verification, cancel: CancellationFlag) throws {
        guard try FileIdentity(directory).directory else { throw FileProblem("本机目录已变更。") }
        let local = try DirectoryComparison.scan(directory, includePackageContents: true, cancel: cancel)
        let expected = verification.snapshot.contents
        guard Set(local.keys) == Set(expected.keys) else { throw FileProblem("本机目录项目与校验记录不一致。") }
        for (name, entry) in local {
            try cancel.check()
            guard let target = expected[name], entry.isFolder == target.attributes.directory,
                  entry.identity.symbolicLink == target.attributes.symbolicLink else {
                throw FileProblem("本机项目类型与校验记录不一致 · " + name)
            }
            let url = directory.appendingPathComponent(name)
            if let link = target.link {
                guard try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == link else {
                    throw FileProblem("本机符号链接与校验记录不一致 · " + name)
                }
            } else if target.attributes.regularFile {
                guard let checksum = verification.checksums[name], entry.isRegularFile,
                      try FileChecksum.sha256(url, expected: entry.identity, cancel: cancel) == checksum else {
                    throw FileProblem("本机文件与校验记录不一致 · " + name)
                }
            }
        }
    }
}
