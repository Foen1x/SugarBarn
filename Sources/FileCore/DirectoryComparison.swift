import Darwin
import Foundation

public struct ComparisonEntry: Sendable {
    public let identity: FileIdentity
    public let isFolder: Bool
    public var isRegularFile: Bool { identity.mode & UInt16(S_IFMT) == UInt16(S_IFREG) }
}

public struct DirectoryDifference: Identifiable, Sendable {
    public enum Kind: String, Sendable {
        case leftOnly = "仅左侧", rightOnly = "仅右侧", metadata = "元数据不同", content = "内容不同"
    }

    public let path: String
    public let kind: Kind
    public let left: ComparisonEntry?
    public let right: ComparisonEntry?
    public var id: String { path }
}

public struct DirectoryComparison: Sendable {
    public let left: FileReference
    public let right: FileReference
    public let differences: [DirectoryDifference]
    let leftEntries: [String: ComparisonEntry]
    let rightEntries: [String: ComparisonEntry]
    private let leftAliases: Set<String>?
    private let rightAliases: Set<String>?
    private let leftCollisions: Set<String>
    private let rightCollisions: Set<String>

    public static func compare(left: FileReference, right: FileReference, verifyContents: Bool,
                               cancel: CancellationFlag) throws -> Self {
        try compare(left: left, right: right, verifyContents: verifyContents, includePackageContents: false, cancel: cancel)
    }

    static func compare(left: FileReference, right: FileReference, verifyContents: Bool, includePackageContents: Bool,
                        excluding: Set<String> = [], cancel: CancellationFlag) throws -> Self {
        let leftURL = try left.resolve()
        let rightURL = try right.resolve()
        let resolvedLeft = leftURL.resolvingSymlinksInPath()
        let resolvedRight = rightURL.resolvingSymlinksInPath()
        try FileOperations.destinationAllowed(source: resolvedLeft, directory: resolvedRight)
        try FileOperations.destinationAllowed(source: resolvedRight, directory: resolvedLeft)
        let leftEntries = try scan(resolvedLeft, includePackageContents: includePackageContents, excluding: excluding, cancel: cancel)
        let rightEntries = try scan(resolvedRight, includePackageContents: includePackageContents, excluding: excluding, cancel: cancel)
        var differences: [DirectoryDifference] = []
        for path in Set(leftEntries.keys).union(rightEntries.keys).sorted(by: {
            let order = $0.localizedStandardCompare($1)
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }) {
            try cancel.check()
            let a = leftEntries[path]
            let b = rightEntries[path]
            let kind: DirectoryDifference.Kind
            switch (a, b) {
            case (nil, _): kind = .rightOnly
            case (_, nil): kind = .leftOnly
            case let (a?, b?):
                let contentA = leftURL.appendingPathComponent(path)
                let contentB = rightURL.appendingPathComponent(path)
                if metadataDiffers(a, b) { kind = .metadata }
                else if verifyContents, a.isRegularFile, b.isRegularFile,
                        try !equalContents(contentA, contentB, a.identity, b.identity, cancel: cancel) {
                    kind = .content
                } else if verifyContents, a.identity.directory, b.identity.directory, !a.isFolder,
                          try !equalPackages(contentA, contentB, a.identity, b.identity, cancel: cancel) {
                    kind = .content
                } else if a.identity.symbolicLink, b.identity.symbolicLink,
                    (try FileManager.default.destinationOfSymbolicLink(atPath: contentA.path))
                    != (try FileManager.default.destinationOfSymbolicLink(atPath: contentB.path)) {
                    kind = .content
                } else { continue }
            }
            differences.append(DirectoryDifference(path: path, kind: kind, left: a, right: b))
        }
        try left.verify(leftURL)
        try right.verify(rightURL)
        let leftAliases = aliases(in: resolvedLeft, paths: leftEntries.keys)
        let rightAliases = aliases(in: resolvedRight, paths: rightEntries.keys)
        return Self(left: left, right: right, differences: differences, leftEntries: leftEntries, rightEntries: rightEntries,
                    leftAliases: leftAliases, rightAliases: rightAliases,
                    leftCollisions: rightAliases == nil ? [] : collisions(in: leftEntries.keys),
                    rightCollisions: leftAliases == nil ? [] : collisions(in: rightEntries.keys))
    }

    private static func aliases(in root: URL, paths: Dictionary<String, ComparisonEntry>.Keys) -> Set<String>? {
        guard (try? root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames == false else {
            return nil
        }
        return Set(paths.map(foldedPath))
    }

    private static func collisions(in paths: Dictionary<String, ComparisonEntry>.Keys) -> Set<String> {
        var seen = Set<String>()
        var repeated = Set<String>()
        for path in paths {
            let folded = foldedPath(path)
            if !seen.insert(folded).inserted { repeated.insert(folded) }
        }
        return repeated
    }

    private static func foldedPath(_ path: String) -> String {
        path.folding(options: .caseInsensitive, locale: nil)
    }

    public func updateIssue(_ row: DirectoryDifference, toRight: Bool) -> String? {
        guard let source = toRight ? row.left : row.right else { return "目标侧独有，保留原项目" }
        guard source.isFolder || source.isRegularFile || source.identity.symbolicLink ||
                source.identity.directory else { return "此文件类型无法传输" }
        if let target = toRight ? row.right : row.left, !(source.isFolder && target.isFolder),
           source.identity.directory || target.identity.directory {
            return "目录或包类型冲突，保留目标项目"
        }
        let targets = toRight ? rightEntries : leftEntries
        let aliases = toRight ? rightAliases : leftAliases
        let collisions = toRight ? leftCollisions : rightCollisions
        var current = row.path
        while !current.isEmpty {
            let folded = Self.foldedPath(current)
            if collisions.contains(folded) { return "来源有大小写不同的同名路径，目标卷无法区分" }
            if targets[current] == nil, aliases?.contains(folded) == true { return "目标已存在大小写不同的同名路径" }
            if current != row.path, targets[current]?.isFolder == false { return "目标上级不是普通目录" }
            current = (current as NSString).deletingLastPathComponent
        }
        return nil
    }

    public func updatePlan(selected: Set<String>, toRight: Bool) -> DirectoryUpdatePlan {
        let entries = differences.filter { selected.contains($0.path) && updateIssue($0, toRight: toRight) == nil }
        return DirectoryUpdatePlan(comparison: self, toRight: toRight, entries: entries)
    }

    static func scan(_ root: URL, includePackageContents: Bool, excluding: Set<String> = [],
                     cancel: CancellationFlag) throws -> [String: ComparisonEntry] {
        var failure: Error?
        var items: [String: ComparisonEntry] = [:]
        let rootDevice = try FileIdentity(root).device
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isPackageKey],
            options: includePackageContents ? [] : [.skipsPackageDescendants], errorHandler: { _, error in failure = error; return false }) else {
            throw FileProblem("无法读取 \(root.path)")
        }
        for case let url as URL in enumerator {
            try cancel.check()
            let path = url.pathComponents.suffix(enumerator.level).joined(separator: "/")
            if excluding.contains(path) { enumerator.skipDescendants(); continue }
            let identity = try FileIdentity(url)
            if includePackageContents && identity.device != rootDevice {
                throw FileProblem("同步范围内有其他挂载卷 · \(url.path)")
            }
            let folder = try identity.directory && (includePackageContents || url.resourceValues(forKeys: [.isPackageKey]).isPackage != true)
            items[path] = ComparisonEntry(identity: identity, isFolder: folder)
        }
        if let failure { throw failure }
        try cancel.check()
        return items
    }

    private static func metadataDiffers(_ a: ComparisonEntry, _ b: ComparisonEntry) -> Bool {
        if a.isFolder && b.isFolder { return (a.identity.mode & 0o777) != (b.identity.mode & 0o777) }
        if a.identity.mode != b.identity.mode || a.isFolder != b.isFolder { return true }
        return a.identity.size != b.identity.size || a.identity.modifiedSeconds != b.identity.modifiedSeconds
            || a.identity.modifiedNanos != b.identity.modifiedNanos
    }

    static func equalContents(_ a: URL, _ b: URL, _ left: FileIdentity, _ right: FileIdentity,
                                      cancel: CancellationFlag) throws -> Bool {
        let lhs = try openRegularFile(a, expected: left)
        defer { try? lhs.close() }
        let rhs = try openRegularFile(b, expected: right)
        defer { try? rhs.close() }
        var equal = try equalStreams(lhs, rhs, cancel: cancel)
        if equal {
            let leftSize = try resourceForkSize(a)
            let rightSize = try resourceForkSize(b)
            equal = leftSize == rightSize
            if equal && leftSize > 0 {
                let first = try FileHandle(forReadingFrom: a.appendingPathComponent("..namedfork/rsrc"))
                defer { try? first.close() }
                let second = try FileHandle(forReadingFrom: b.appendingPathComponent("..namedfork/rsrc"))
                defer { try? second.close() }
                equal = try equalStreams(first, second, cancel: cancel)
            }
            guard try resourceForkSize(a) == leftSize, try resourceForkSize(b) == rightSize else {
                throw FileProblem("校验资源分支期间文件已变更。")
            }
        }
        guard try FileIdentity(a) == left, try FileIdentity(b) == right else {
            throw FileProblem("校验期间文件已变更，请重新比较。")
        }
        return equal
    }

    private static func equalStreams(_ lhs: FileHandle, _ rhs: FileHandle, cancel: CancellationFlag) throws -> Bool {
        while true {
            try cancel.check()
            let x = try lhs.read(upToCount: 1024 * 1024) ?? Data()
            let y = try rhs.read(upToCount: 1024 * 1024) ?? Data()
            if x != y { return false }
            if x.isEmpty { return true }
        }
    }

    static func resourceForkSize(_ url: URL) throws -> Int {
        let length = url.withUnsafeFileSystemRepresentation {
            getxattr($0!, "com.apple.ResourceFork", nil, 0, 0, XATTR_NOFOLLOW)
        }
        if length >= 0 { return length }
        if errno == ENOATTR || errno == ENOTSUP { return 0 }
        throw posixError(errno, url)
    }

    private static func equalPackages(_ a: URL, _ b: URL, _ left: FileIdentity, _ right: FileIdentity,
                                      cancel: CancellationFlag) throws -> Bool {
        let lhs = try scan(a, includePackageContents: true, cancel: cancel)
        let rhs = try scan(b, includePackageContents: true, cancel: cancel)
        guard lhs.count == rhs.count else { return false }
        for (path, item) in lhs {
            try cancel.check()
            guard let other = rhs[path], !metadataDiffers(item, other) else { return false }
            let first = a.appendingPathComponent(path)
            let second = b.appendingPathComponent(path)
            if item.isRegularFile, try !equalContents(first, second, item.identity, other.identity, cancel: cancel) {
                return false
            }
            if item.identity.symbolicLink, try FileManager.default.destinationOfSymbolicLink(atPath: first.path) !=
                FileManager.default.destinationOfSymbolicLink(atPath: second.path) { return false }
        }
        guard try FileIdentity(a) == left, try FileIdentity(b) == right else {
            throw FileProblem("校验期间软件包已变更，请重新比较。")
        }
        return true
    }

    static func openRegularFile(_ url: URL, expected: FileIdentity) throws -> FileHandle {
        let descriptor = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard descriptor >= 0 else { throw posixError(errno, url) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & UInt16(S_IFMT) == UInt16(S_IFREG),
              info.st_ino == expected.inode, info.st_dev == expected.device else {
            close(descriptor)
            throw FileProblem("校验前文件已变更 · \(url.path)")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}

public final class DirectoryUpdatePlan: @unchecked Sendable {
    public let source: FileReference
    public let target: FileReference
    public let paths: [String]
    private let selected: Set<String>
    private let sourceEntries: [String: ComparisonEntry]
    private let targetEntries: [String: ComparisonEntry]
    private let lock = NSLock()
    private var createdFolders: [String: FileIdentity] = [:]

    init(comparison: DirectoryComparison, toRight: Bool, entries: [DirectoryDifference]) {
        source = toRight ? comparison.left : comparison.right
        target = toRight ? comparison.right : comparison.left
        sourceEntries = toRight ? comparison.leftEntries : comparison.rightEntries
        targetEntries = toRight ? comparison.rightEntries : comparison.leftEntries
        let targets = targetEntries
        let sources = sourceEntries
        selected = Set(entries.map(\.path))
        paths = entries.map(\.path).sorted { lhs, rhs in
            let lhsMetadata = targets[lhs]?.isFolder == true && sources[lhs]?.isFolder == true
            let rhsMetadata = targets[rhs]?.isFolder == true && sources[rhs]?.isFolder == true
            if lhsMetadata != rhsMetadata { return !lhsMetadata }
            let leftDepth = lhs.split(separator: "/").count
            let rightDepth = rhs.split(separator: "/").count
            return leftDepth == rightDepth ? lhs < rhs : lhsMetadata ? leftDepth > rightDepth : leftDepth < rightDepth
        }
    }

    public func apply(path: String, cancel: CancellationFlag,
                      onProgress: @escaping (Int64) -> Void = { _ in }) throws -> TransferOutcome {
        try lock.withLock {
            try withWritableFolders { access in
                try cancel.check()
                let sourceRoot = try source.resolve()
                let targetRoot = try target.resolve()
                guard selected.contains(path), let entry = sourceEntries[path] else { throw FileProblem("此项目未列入更新预览。") }
                let sourceURL = sourceRoot.appendingPathComponent(path)
                let targetURL = targetRoot.appendingPathComponent(path)
                try verifySourceAncestors(of: path, in: sourceRoot)
                let expected = targetEntries[path]
                let current = try FileIdentity(sourceURL)
                guard entry.isFolder ? current.sameObject(as: entry.identity) && current.mode == entry.identity.mode
                                     : current == entry.identity else { throw FileProblem("来源已变更，请重新比较。") }

                if entry.isFolder && expected == nil {
                    let folder = try ensureFolder(path, in: targetRoot, cancel: cancel, writableLeaf: false, access: &access)
                    return .finished(TransferResult(destination: folder, undo: nil, warning: nil))
                }
                let parent = try ensureFolder((path as NSString).deletingLastPathComponent, in: targetRoot, cancel: cancel,
                                              writableLeaf: true, access: &access)
                let existing = try FileIdentity.existing(targetURL)
                let validTarget: Bool
                if let expected, expected.isFolder {
                    validTarget = existing?.sameObject(as: expected.identity) == true && existing?.mode == expected.identity.mode
                } else {
                    validTarget = existing == expected?.identity
                }
                guard validTarget else { throw FileProblem("预览后目标已变更，请重新比较。") }
                if entry.isFolder, let expected {
                    try updateMode(of: targetURL, from: expected.identity, to: entry.identity.mode)
                    return .finished(TransferResult(destination: targetURL, undo: nil, warning: nil))
                }
                let outcome = try FileOperations.transfer(sourceURL, to: parent, kind: .copy, targetVolume: VolumeReference(parent),
                    cancel: cancel, choice: expected == nil ? nil : .replace, expectedTarget: expected?.identity,
                    expectedSource: entry.identity,
                    onProgress: onProgress)
                guard case .finished = outcome else { throw FileProblem("目标已变更，请重新比较。") }
                return outcome
            }
        }
    }

    private struct FolderAccess {
        let descriptor: Int32
        let mode: UInt16
        let url: URL
    }

    private func withWritableFolders<T>(_ work: (inout [FolderAccess]) throws -> T) throws -> T {
        var access: [FolderAccess] = []
        let result = Result { try work(&access) }
        var failures: [String] = []
        for folder in access.reversed() {
            if fchmod(folder.descriptor, folder.mode) != 0 {
                failures.append(posixError(errno, folder.url).localizedDescription)
            }
            close(folder.descriptor)
        }
        if !failures.isEmpty {
            throw FileProblem("无法恢复新建目录权限 · " + failures.joined(separator: " · "))
        }
        return try result.get()
    }

    private func allowWriting(_ url: URL, identity: FileIdentity, access: inout [FolderAccess]) throws {
        let mode = identity.mode & 0o7777
        guard mode & 0o300 != 0o300 else { return }
        let descriptor = url.withUnsafeFileSystemRepresentation { open($0!, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW) }
        guard descriptor >= 0 else { throw posixError(errno, url) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, FileIdentity(info).sameObject(as: identity), info.st_mode == identity.mode else {
            close(descriptor)
            throw FileProblem("目标目录已变更 · \(url.path)")
        }
        guard fchmod(descriptor, mode | 0o300) == 0 else {
            let error = posixError(errno, url)
            close(descriptor)
            throw error
        }
        access.append(FolderAccess(descriptor: descriptor, mode: mode, url: url))
    }

    private func updateMode(of url: URL, from expected: FileIdentity, to mode: UInt16) throws {
        let directory = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
        guard directory >= 0 else { throw posixError(errno, url) }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_dev == expected.device, info.st_ino == expected.inode,
              info.st_mode == expected.mode, info.st_birthtimespec.tv_sec == expected.birthSeconds,
              info.st_birthtimespec.tv_nsec == expected.birthNanos else {
            throw FileProblem("预览后目标已变更，请重新比较。")
        }
        guard fchmod(directory, (expected.mode & 0o7000) | (mode & 0o777)) == 0 else { throw posixError(errno, url) }
    }

    private func verifySourceAncestors(of path: String, in root: URL) throws {
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty {
            guard let expected = sourceEntries[parent], expected.isFolder,
                  try FileIdentity(root.appendingPathComponent(parent)).sameObject(as: expected.identity) else {
                throw FileProblem("来源上级目录已变更 · \(parent)")
            }
            parent = (parent as NSString).deletingLastPathComponent
        }
    }

    private func ensureFolder(_ relative: String, in root: URL, cancel: CancellationFlag, writableLeaf: Bool,
                              access: inout [FolderAccess]) throws -> URL {
        var current = root
        var path = ""
        for part in relative.split(separator: "/") {
            try cancel.check()
            try target.verify(root)
            path = path.isEmpty ? String(part) : path + "/" + part
            current.appendPathComponent(String(part), isDirectory: true)
            if let expected = targetEntries[path]?.identity ?? createdFolders[path] {
                let actual = try FileIdentity(current)
                guard actual.directory && actual.sameObject(as: expected) else {
                    throw FileProblem("目标上级目录已变更 · \(current.path)")
                }
            } else {
                guard let source = sourceEntries[path], source.isFolder, try FileIdentity.existing(current) == nil else {
                    throw FileProblem("目标上级目录无法创建 · \(current.path)")
                }
                try FileManager.default.createDirectory(at: current, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: Int(source.identity.mode & 0o777)])
                createdFolders[path] = try FileIdentity(current)
            }
            if targetEntries[path] == nil, let created = createdFolders[path], writableLeaf || path != relative {
                try allowWriting(current, identity: created, access: &access)
            }
        }
        return current
    }
}
