import Darwin
import Foundation

public struct DiskSurvey: Sendable {
    public struct Folder: Identifiable, Sendable {
        public var id: String { path }
        public let path: String
        public fileprivate(set) var bytes: Int64
        public fileprivate(set) var files: Int
    }

    public struct Copy: Identifiable, Sendable {
        public var id: String { path }
        public let path: String
        public let bytes: Int64
        public let modified: Date

        fileprivate let allocated: Int64
        fileprivate let identity: FileIdentity
        fileprivate let links: UInt16
        fileprivate let mayShareBlocks: Bool
    }

    public struct Group: Identifiable, Sendable {
        public let id: Int
        public let copies: [Copy]
        public var bytes: Int64 { copies.first?.bytes ?? 0 }
    }

    public struct RemovalPreview: Sendable {
        public let count: Int
        public let bytes: Int64
    }

    public struct RemovalResult: Sendable {
        public let removed: [UndoRecord]
        public let failures: [String: String]
        public let cancelled: Bool
    }

    private struct Object: Hashable {
        let device: Int32
        let inode: UInt64

        init(_ identity: FileIdentity) {
            device = identity.device
            inode = identity.inode
        }
    }

    private struct Allocation {
        let folder: String
        let bytes: Int64
    }

    public let root: FileReference
    public let folders: [String: Folder]
    public let groups: [Group]
    public let issues: [String: String]
    private let directoryIdentities: [String: FileIdentity]

    public static func scan(root: FileReference, includeHidden: Bool, cancel: CancellationFlag) throws -> Self {
        let base = try root.resolve().resolvingSymlinksInPath()
        let baseInfo = try statInfo(base)
        let baseIdentity = FileIdentity(baseInfo)
        guard baseIdentity.directory else { throw FileProblem("请选择实际目录。") }
        var folders = ["": Folder(path: "", bytes: 0, files: 0)]
        var directories = ["": baseIdentity]
        var issues: [String: String] = [:]
        var copies: [Copy] = []
        var allocations: [Object: Allocation] = [:]
        func countSpace(_ info: stat, in folder: String) {
            let object = Object(FileIdentity(info))
            if let first = allocations[object], first.folder <= folder { return }
            allocations[object] = Allocation(folder: folder, bytes: info.st_blocks * 512)
        }
        countSpace(baseInfo, in: "")
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !includeHidden { options.insert(.skipsHiddenFiles) }
        guard let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isPackageKey, .mayShareFileContentKey], options: options,
            errorHandler: { url, error in
                issues[url.path] = error.localizedDescription
                return true
            }) else { throw FileProblem("无法读取目录 · \(base.path)") }

        for case let file as URL in enumerator {
            try cancel.check()
            let path = file.pathComponents.suffix(enumerator.level).joined(separator: "/")
            do {
                let info = try statInfo(file)
                let identity = FileIdentity(info)
                if identity.device != baseIdentity.device {
                    enumerator.skipDescendants()
                    issues[path] = "已跳过其他挂载卷"
                } else if identity.directory {
                    let package = try file.resourceValues(forKeys: [.isPackageKey]).isPackage == true
                    folders[path] = Folder(path: path, bytes: 0, files: package ? 1 : 0)
                    directories[path] = identity
                    countSpace(info, in: path)
                    if package {
                        try scanPackage(file, rootDevice: baseIdentity.device, includeHidden: includeHidden, cancel: cancel) { info in
                            countSpace(info, in: path)
                        }
                    }
                } else {
                    let parent = (path as NSString).deletingLastPathComponent
                    countSpace(info, in: parent)
                    let allocated = info.st_blocks * 512
                    folders[parent]?.files += 1
                    if identity.mode & UInt16(S_IFMT) == UInt16(S_IFREG) {
                        copies.append(Copy(path: path, bytes: identity.size,
                                           modified: Date(timeIntervalSince1970: Double(identity.modifiedSeconds)),
                                           allocated: allocated, identity: identity, links: info.st_nlink,
                                           mayShareBlocks: (try? file.resourceValues(forKeys: [.mayShareFileContentKey]))?.mayShareFileContent == true))
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                issues[path] = error.localizedDescription
            }
        }
        if let failure = issues[base.path] { throw FileProblem(failure) }
        for allocation in allocations.values { folders[allocation.folder]?.bytes += allocation.bytes }

        var objects: Set<Object> = []
        var candidates: [Int64: [Copy]] = [:]
        for copy in copies.sorted(by: { $0.path < $1.path }) {
            if objects.insert(Object(copy.identity)).inserted {
                candidates[copy.bytes, default: []].append(copy)
            }
        }
        for path in folders.keys.sorted(by: { $0.split(separator: "/").count > $1.split(separator: "/").count }) where !path.isEmpty {
            guard let child = folders[path] else { continue }
            let parent = (path as NSString).deletingLastPathComponent
            folders[parent]?.bytes += child.bytes
            folders[parent]?.files += child.files
        }

        var groups: [Group] = []
        for sameSize in candidates.values where sameSize.count > 1 {
            var buckets: [Data: [Copy]] = [:]
            for copy in sameSize {
                try cancel.check()
                do {
                    let url = base.appendingPathComponent(copy.path)
                    let digest = try FileChecksum.sha256(url, expected: copy.identity, cancel: cancel)
                    buckets[digest, default: []].append(copy)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    issues[copy.path] = error.localizedDescription
                }
            }
            for matches in buckets.values where matches.count > 1 {
                var verified: [[Copy]] = []
                for copy in matches {
                    do {
                        var match: Int?
                        for index in verified.indices where try sameContent(copy, verified[index][0], in: base, cancel: cancel) {
                            match = index
                            break
                        }
                        if let match { verified[match].append(copy) }
                        else { verified.append([copy]) }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        issues[copy.path] = error.localizedDescription
                    }
                }
                for group in verified where group.count > 1 {
                    groups.append(Group(id: groups.count, copies: group))
                }
            }
        }
        _ = try root.resolve()
        try cancel.check()
        return Self(root: root, folders: folders, groups: groups.sorted {
            $0.bytes == $1.bytes ? ($0.copies.first?.path ?? "") < ($1.copies.first?.path ?? "") : $0.bytes > $1.bytes
        }, issues: issues, directoryIdentities: directories)
    }

    public func children(of folder: String) -> [Folder] {
        folders.values.filter { !$0.path.isEmpty && ($0.path as NSString).deletingLastPathComponent == folder }
            .sorted { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }
    }

    public func removalPreview(keeping: [Int: Set<String>]) -> RemovalPreview {
        var count = 0
        var bytes: Int64 = 0
        for group in groups {
            guard let keepers = keeping[group.id], !keepers.isEmpty, keepers.isSubset(of: Set(group.copies.map(\.path))) else { continue }
            for copy in group.copies where !keepers.contains(copy.path) {
                count += 1
                if copy.links == 1 && !copy.mayShareBlocks { bytes += copy.allocated }
            }
        }
        return RemovalPreview(count: count, bytes: bytes)
    }

    public func removeDuplicates(keeping: [Int: Set<String>], cancel: CancellationFlag) throws -> RemovalResult {
        let available = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, Set($0.copies.map(\.path))) })
        guard keeping.allSatisfy({ group, paths in available[group].map { paths.isSubset(of: $0) } == true }) else {
            throw FileProblem("请选择扫描结果中的保留副本。")
        }
        var removed: [UndoRecord] = []
        var failures: [String: String] = [:]
        for group in groups {
            guard let keepers = keeping[group.id], !keepers.isEmpty else { continue }
            let retained = group.copies.filter { keepers.contains($0.path) }
            for copy in group.copies where !keepers.contains(copy.path) && !cancel.isCancelled {
                do {
                    let base = try root.resolve().resolvingSymlinksInPath()
                    try verifyAncestors(of: copy.path, in: base)
                    var hasKeeper = false
                    for keeper in retained {
                        do {
                            try verifyAncestors(of: keeper.path, in: base)
                            if try Self.sameContent(copy, keeper, in: base, cancel: cancel) {
                                hasKeeper = true
                                break
                            }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            continue
                        }
                    }
                    guard hasKeeper else { throw FileProblem("无法确认仍有内容一致的保留副本，请重新扫描。") }
                    let candidate = base.appendingPathComponent(copy.path)
                    guard try FileIdentity(candidate) == copy.identity else { throw FileProblem("文件在扫描后已变更。") }
                    try cancel.check()
                    removed.append(try FileOperations.trash(candidate))
                } catch is CancellationError {
                    break
                } catch {
                    failures[copy.path] = error.localizedDescription
                }
            }
        }
        return RemovalResult(removed: removed, failures: failures, cancelled: cancel.isCancelled)
    }

    private func verifyAncestors(of path: String, in root: URL) throws {
        var current = (path as NSString).deletingLastPathComponent
        while !current.isEmpty {
            guard let expected = directoryIdentities[current],
                  try FileIdentity(root.appendingPathComponent(current)).sameObject(as: expected) else {
                throw FileProblem("来源上级目录已变更 · \(current)")
            }
            current = (current as NSString).deletingLastPathComponent
        }
    }

    private static func sameContent(_ first: Copy, _ second: Copy, in root: URL, cancel: CancellationFlag) throws -> Bool {
        let left = root.appendingPathComponent(first.path)
        let right = root.appendingPathComponent(second.path)
        return try DirectoryComparison.equalContents(left, right, first.identity, second.identity, cancel: cancel)
    }

    private static func scanPackage(_ package: URL, rootDevice: Int32, includeHidden: Bool, cancel: CancellationFlag,
                                    countSpace: (stat) -> Void) throws {
        var failure: Error?
        guard let entries = FileManager.default.enumerator(at: package, includingPropertiesForKeys: nil,
            options: includeHidden ? [] : [.skipsHiddenFiles], errorHandler: { _, error in failure = error; return false }) else {
            throw FileProblem("无法统计软件包 · \(package.path)")
        }
        for case let url as URL in entries {
            try cancel.check()
            let info = try statInfo(url)
            let identity = FileIdentity(info)
            if identity.device != rootDevice { entries.skipDescendants(); continue }
            countSpace(info)
        }
        if let failure { throw failure }
    }

    private static func statInfo(_ url: URL) throws -> stat {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0!, &info) }) == 0 else { throw posixError(errno, url) }
        return info
    }
}
