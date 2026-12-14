import Darwin
import Foundation
import UniformTypeIdentifiers

public struct FileEntry: Identifiable, Hashable, Sendable {
    static let listingKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isAliasFileKey, .isHiddenKey,
        .fileSizeKey, .contentModificationDateKey, .contentTypeKey, .isUbiquitousItemKey
    ]
    public static let keys = listingKeys.union([.totalFileAllocatedSizeKey, .creationDateKey, .contentAccessDateKey, .tagNamesKey])

    public let url: URL
    public let isDirectory: Bool
    public let isPackage: Bool
    public let isLink: Bool
    public let isAlias: Bool
    public let size: Int
    public let allocatedSize: Int?
    public let created: Date?
    public let modified: Date?
    public let accessed: Date?
    public let tags: [String]
    public let contentType: UTType?
    public let type: String
    public let cloudStatus: CloudFileStatus?
    public var id: String { url.path }
    public var name: String { url.lastPathComponent }
    public var browsable: Bool { isDirectory && !isPackage }

    public init(_ url: URL) throws {
        var typeNames: [UTType: String] = [:]
        try self.init(url, keys: Self.keys, typeNames: &typeNames)
    }

    fileprivate init(_ url: URL, keys: Set<URLResourceKey>, typeNames: inout [UTType: String]) throws {
        let values = try url.resourceValues(forKeys: keys)
        self.url = URL(fileURLWithPath: url.path, isDirectory: values.isDirectory == true)
        isDirectory = values.isDirectory == true
        isPackage = values.isPackage == true
        isLink = values.isSymbolicLink == true
        isAlias = values.isAliasFile == true
        size = values.fileSize ?? 0
        allocatedSize = values.totalFileAllocatedSize
        created = values.creationDate
        modified = values.contentModificationDate
        accessed = values.contentAccessDate
        tags = values.tagNames ?? []
        contentType = values.contentType
        cloudStatus = CloudFileStatus.read(url, ubiquitous: values.isUbiquitousItem == true)
        if isLink { type = "符号链接" }
        else if isAlias { type = "替身" }
        else if let contentType, let cached = typeNames[contentType] { type = cached }
        else if let contentType, let description = contentType.localizedDescription {
            typeNames[contentType] = description
            type = description
        } else {
            type = isDirectory ? "文件夹" : "文件"
        }
    }

    public func displayName(showExtensions: Bool) -> String {
        showExtensions || browsable || url.pathExtension.isEmpty
            ? name : url.deletingPathExtension().lastPathComponent
    }

    public var sizeLabel: String {
        browsable ? "—" : ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
}

public enum DirectorySort: String, CaseIterable, Codable, Sendable {
    case name = "名称", type = "类型", size = "大小", modified = "修改时间", location = "所在目录"

    public func order(_ entries: [FileEntry], ascending: Bool, folderSizes: [String: Int64] = [:],
                      foldersFirst: Bool = false) -> [FileEntry] {
        guard entries.count > 1 else { return entries }
        let names = entries.map(\.name)
        let sizes = self == .size ? entries.map { (folderSizes.isEmpty ? nil : folderSizes[$0.id]) ?? Int64($0.size) } : []
        let locations = self == .location ? entries.map { $0.url.deletingLastPathComponent().path } : []
        let indexes = entries.indices.sorted { left, right in
            if foldersFirst, entries[left].browsable != entries[right].browsable {
                return entries[left].browsable
            }
            let result: ComparisonResult
            switch self {
            case .name: result = names[left].localizedStandardCompare(names[right])
            case .type: result = entries[left].type.localizedStandardCompare(entries[right].type)
            case .size:
                let leftBytes = sizes[left]
                let rightBytes = sizes[right]
                result = leftBytes == rightBytes ? .orderedSame : leftBytes < rightBytes ? .orderedAscending : .orderedDescending
            case .modified:
                result = (entries[left].modified ?? .distantPast).compare(entries[right].modified ?? .distantPast)
            case .location:
                result = locations[left].localizedStandardCompare(locations[right])
            }
            let byName = result == .orderedSame && self != .name ? names[left].localizedStandardCompare(names[right]) : result
            if byName == .orderedSame { return entries[left].id < entries[right].id }
            return ascending ? byName == .orderedAscending : byName == .orderedDescending
        }
        return indexes.map { entries[$0] }
    }
}

public final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false
    public init() {}
    public var isCancelled: Bool { lock.withLock { requested } }
    public func cancel() { lock.withLock { requested = true } }

    public func check() throws {
        if isCancelled { throw CancellationError() }
    }
}

public enum DirectoryReader {
    public static func entries(in directory: URL, showHidden: Bool, cancel: CancellationFlag? = nil,
                               includeDetailMetadata: Bool = true) throws -> [FileEntry] {
        try cancel?.check()
        let options: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
        let keys = includeDetailMetadata ? FileEntry.keys : FileEntry.listingKeys
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [], options: options)
        var entries: [FileEntry] = []
        entries.reserveCapacity(urls.count)
        var typeNames: [UTType: String] = [:]
        for url in urls {
            try cancel?.check()
            if let entry = autoreleasepool(invoking: {
                defer { (url as NSURL).removeAllCachedResourceValues() }
                return try? FileEntry(url, keys: keys, typeNames: &typeNames)
            }) {
                entries.append(entry)
            }
        }
        return entries
    }

    public static func folders(in directory: URL, showHidden: Bool, dateKey: URLResourceKey? = nil,
                               cancel: CancellationFlag? = nil) throws -> [FileEntry] {
        try cancel?.check()
        let options: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
        let directoryKey: Set<URLResourceKey> = [.isDirectoryKey]
        var folderKeys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey]
        if let dateKey { folderKeys.insert(dateKey) }
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                                                               options: options)
        var folders: [FileEntry] = []
        var typeNames: [UTType: String] = [:]
        for url in urls {
            try cancel?.check()
            guard (try? url.resourceValues(forKeys: directoryKey))?.isDirectory == true else { continue }
            if let entry = try? FileEntry(url, keys: folderKeys, typeNames: &typeNames), entry.browsable {
                folders.append(entry)
            }
        }
        return folders
    }

    public static func matches(_ name: String, query: String) -> Bool {
        name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
    }

    public static func search(
        in directory: URL, query: String, showHidden: Bool, cancel: CancellationFlag, includeDetailMetadata: Bool = true,
        onBatch: ([FileEntry], Int) -> Void
    ) throws -> Int {
        try scan(in: directory, showHidden: showHidden, cancel: cancel, includeDetailMetadata: includeDetailMetadata, onBatch: onBatch,
                 nameMatches: { matches($0, query: query) }, include: { _ in true })
    }

    static func scan(
        in directory: URL, showHidden: Bool, cancel: CancellationFlag, includeDetailMetadata: Bool = true,
        onBatch: ([FileEntry], Int) -> Void, nameMatches: (String) -> Bool = { _ in true },
        include: (FileEntry) throws -> Bool
    ) throws -> Int {
        var skipped = 0
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !showHidden { options.insert(.skipsHiddenFiles) }
        _ = try FileIdentity(directory)
        let keys = includeDetailMetadata ? FileEntry.keys : FileEntry.listingKeys
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [], options: options,
            errorHandler: { _, _ in skipped += 1; return !cancel.isCancelled }
        ) else { throw FileProblem("无法读取 \(directory.path)") }
        var batch: [FileEntry] = []
        var typeNames: [UTType: String] = [:]
        for case let url as URL in enumerator {
            try cancel.check()
            // The enumerator does not descend into symbolic links.
            guard nameMatches(url.lastPathComponent) else { continue }
            do {
                let match = try autoreleasepool {
                    let entry = try FileEntry(url, keys: keys, typeNames: &typeNames)
                    return try include(entry) ? entry : nil
                }
                if let match { batch.append(match) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                skipped += 1
            }
            if batch.count == 128 {
                onBatch(batch, skipped)
                batch.removeAll(keepingCapacity: true)
            }
        }
        try cancel.check()
        if !batch.isEmpty { onBatch(batch, skipped) }
        return skipped
    }
}

public struct FileProblem: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct FileIdentity: Equatable, Codable, Sendable {
    public let device: Int32
    public let inode: UInt64
    public let mode: UInt16
    public let size: Int64
    public let modifiedSeconds: Int
    public let modifiedNanos: Int
    public let birthSeconds: Int
    public let birthNanos: Int
    public var directory: Bool { mode & UInt16(S_IFMT) == UInt16(S_IFDIR) }
    public var symbolicLink: Bool { mode & UInt16(S_IFMT) == UInt16(S_IFLNK) }

    public init(_ url: URL, follow: Bool = false) throws {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return follow ? fstatat(AT_FDCWD, path, &info, 0) : lstat(path, &info)
        }
        guard result == 0 else { throw posixError(errno, url) }
        self.init(info)
    }

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        mode = info.st_mode
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanos = info.st_birthtimespec.tv_nsec
    }

    public func sameObject(as other: Self) -> Bool {
        device == other.device && sameVolumeObject(as: other)
    }

    fileprivate func sameVolumeObject(as other: Self) -> Bool {
        inode == other.inode && birthSeconds == other.birthSeconds && birthNanos == other.birthNanos
    }

    public static func existing(_ url: URL) throws -> Self? {
        do { return try Self(url) }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return nil }
    }
}

func posixError(_ code: Int32, _ url: URL) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
        NSFilePathErrorKey: url.path,
        NSLocalizedDescriptionKey: "\(url.path) · \(String(cString: strerror(code)))"
    ])
}

public struct VolumeReference: Equatable, Codable, Sendable {
    public let root: URL
    public let name: String
    public let uuid: String?
    public let smbURL: URL?
    public let smbAccountID: String?

    public init(_ location: URL) throws {
        if let mount = SMBMount.covering(location) {
            root = mount.root
            name = mount.root.lastPathComponent
            uuid = nil
            smbURL = mount.serverURL
            smbAccountID = mount.accountID
            return
        }
        let resolved = URL(fileURLWithPath: location.resolvingSymlinksInPath().path)
        let info = try resolved.resourceValues(forKeys: [.volumeURLKey, .volumeNameKey, .volumeUUIDStringKey, .volumeIsLocalKey])
        let volumeRoot = info.volume ?? URL(fileURLWithPath: "/")
        root = volumeRoot
        name = info.volumeName ?? root.lastPathComponent
        uuid = info.volumeUUIDString
        smbURL = nil
        smbAccountID = nil
    }

    public var currentRoot: URL? {
        if let smbURL {
            return SMBMount.mounted().first {
                $0.root.path == root.path && $0.serverURL == smbURL && $0.accountID == smbAccountID
            }?.root
        }
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeUUIDStringKey, .volumeNameKey], options: []
        ) ?? []
        return volumes.first { url in
            if let uuid { return (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString == uuid }
            return url.path == root.path
                && (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName == name
        }
    }

    public func resolve(_ url: URL) -> URL? {
        guard let mounted = currentRoot else { return nil }
        if mounted.path == root.path { return url }
        let prefix = root.pathComponents
        guard url.pathComponents.starts(with: prefix) else { return url }
        return url.pathComponents.dropFirst(prefix.count).reduce(mounted) { $0.appendingPathComponent($1) }
    }
}

public struct LocationReference: Identifiable, Equatable, Codable, Sendable {
    public var id: String { url.path }
    public let url: URL
    public let volume: VolumeReference?
    public var name: String { url.path == "/" ? (volume?.name ?? "/") : url.lastPathComponent }

    public init(_ url: URL) {
        self.url = url
        let isLink = (try? FileIdentity(url))?.symbolicLink == true
        volume = try? VolumeReference(isLink ? url.deletingLastPathComponent() : url)
    }

    public var availableURL: URL? {
        if let volume { return volume.resolve(url) }
        return url
    }
}

/// A file chosen for an action. A reused pathname must not silently select a new object.
public struct FileReference: Sendable {
    public let location: LocationReference
    private let identity: FileIdentity?
    private let follow: Bool

    public init(_ url: URL, follow: Bool = false) {
        location = LocationReference(url)
        identity = try? FileIdentity(url, follow: follow)
        self.follow = follow
    }

    public init(location: LocationReference, follow: Bool) {
        self.location = location
        self.follow = follow
        identity = location.availableURL.flatMap { try? FileIdentity($0, follow: follow) }
    }

    public func resolve() throws -> URL {
        guard let url = location.availableURL else {
            throw FileProblem("卷「\(location.volume?.name ?? location.name)」已断开 · \(location.url.path)")
        }
        try verify(url)
        return url
    }

    public func verify(_ url: URL) throws {
        try verifyIdentity(FileIdentity(url, follow: follow), at: url)
    }

    func verifyIdentity(_ current: FileIdentity, at url: URL) throws {
        guard let identity else { throw FileProblem("原项目不可用 · \(location.url.path)") }
        let volumeURL = !follow && current.symbolicLink ? url.deletingLastPathComponent() : url
        let currentVolume = try VolumeReference(volumeURL)
        if let originalVolume = location.volume {
            let matches = originalVolume.uuid.map { $0 == currentVolume.uuid } ?? (originalVolume == currentVolume)
            guard matches else { throw FileProblem("卷已更换 · \(location.url.path)") }
        }
        let sameObject = location.volume?.uuid == nil
            ? identity.sameObject(as: current) : identity.sameVolumeObject(as: current)
        guard sameObject else { throw FileProblem("原项目已被替换 · \(location.url.path)") }
    }
}
