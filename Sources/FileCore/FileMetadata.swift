import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct SelectionMetadata: Sendable {
    public var totalBytes: Int64 = 0
    public var failures: [MetadataFailure] = []
    public var tags: [String] = []
    public var imageDimensions: [Int] = []
    public var permissions: String?
}

public struct MetadataFailure: Identifiable, Sendable {
    public var id = UUID()
    public let path: String
    public let reason: String

    fileprivate init(_ url: URL, _ error: Error) {
        path = url.path
        reason = error.localizedDescription
    }
}

public struct PermissionChange: Equatable, Sendable {
    public var enabledBits: UInt16 = 0
    public var disabledBits: UInt16 = 0
    public var locked: Bool?
    public var isEmpty: Bool { enabledBits == 0 && disabledBits == 0 && locked == nil }
    public init() {}
}

public struct PermissionPreview: Sendable {
    public var targets: [FileReference] = []
    public var failures: [MetadataFailure] = []
}

public struct MetadataChangeResult: Sendable {
    public var completed = 0
    public var failures: [MetadataFailure] = []
}

public enum FileMetadata {
    public static func inspect(_ references: [FileReference]) -> SelectionMetadata {
        var result = SelectionMetadata()
        var seen: Set<String> = []
        for reference in references {
            let original = reference.location.url
            do {
                let url = try reference.resolve()
                try walk(url, recursive: references.count > 1, onFailure: { result.failures.append($0) }) { child, info in
                    if seen.insert(child.path).inserted, info.st_mode & UInt16(S_IFMT) != UInt16(S_IFDIR) {
                        result.totalBytes += info.st_size
                    }
                }
                if references.count == 1 {
                    let info = try statItem(url)
                    let mode = info.st_mode & 0o7777
                    let locked = info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0
                    result.permissions = String(format: "%04o · UID %d · GID %d", mode, info.st_uid, info.st_gid)
                        + (locked ? " · 已锁定" : "")
                    guard info.st_mode & UInt16(S_IFMT) != UInt16(S_IFLNK) else { continue }
                    if info.st_flags & UInt32(SF_DATALESS) == 0,
                       try url.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .image) == true {
                        result.imageDimensions = imageDimensions(url)
                    }
                    result.tags = try url.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
                }
            } catch {
                result.failures.append(MetadataFailure(original, error))
            }
        }
        return result
    }

    public static func editTag(_ tag: String, add: Bool, references: [FileReference]) -> MetadataChangeResult {
        var result = MetadataChangeResult()
        for reference in references {
            do {
                let url = try reference.resolve()
                guard try !FileIdentity(url).symbolicLink else { throw FileProblem("符号链接没有可编辑的 Finder 标签。") }
                var tags = try url.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
                if add, !tags.contains(tag) { tags.append(tag) }
                if !add { tags.removeAll { $0 == tag } }
                try (url as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
                result.completed += 1
            } catch {
                result.failures.append(MetadataFailure(reference.location.url, error))
            }
        }
        return result
    }

    public static func previewPermissions(_ references: [FileReference], recursive: Bool) -> PermissionPreview {
        var preview = PermissionPreview()
        var seen: Set<String> = []
        for reference in references {
            do {
                let url = try reference.resolve()
                try walk(url, recursive: recursive, onFailure: { preview.failures.append($0) }) { child, info in
                    guard seen.insert(child.path).inserted else { return }
                    if info.st_mode & UInt16(S_IFMT) == UInt16(S_IFLNK) {
                        preview.failures.append(MetadataFailure(child, FileProblem("符号链接已跳过。")))
                    } else {
                        preview.targets.append(FileReference(child))
                    }
                }
            } catch { preview.failures.append(MetadataFailure(reference.location.url, error)) }
        }
        // Change descendants first so restrictive directory permissions cannot hide pending items.
        preview.targets.sort { $0.location.url.pathComponents.count > $1.location.url.pathComponents.count }
        return preview
    }

    public static func applyPermissions(_ change: PermissionChange, preview: PermissionPreview) -> MetadataChangeResult {
        var result = MetadataChangeResult()
        result.failures = preview.failures
        for reference in preview.targets {
            do {
                let url = try reference.resolve()
                try changePermissions(change, reference: reference, at: url)
                result.completed += 1
            } catch { result.failures.append(MetadataFailure(reference.location.url, error)) }
        }
        return result
    }

    private static func statItem(_ url: URL) throws -> stat {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0!, &info) }) == 0 else {
            throw posixError(errno, url)
        }
        return info
    }

    private static func imageDimensions(_ url: URL) -> [Int] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return [] }
        return [width, height]
    }

    private static func walk(_ url: URL, recursive: Bool, onFailure: @escaping (MetadataFailure) -> Void,
                             visit: (URL, stat) throws -> Void) throws {
        let info = try statItem(url)
        try visit(url, info)
        guard recursive, info.st_mode & UInt16(S_IFMT) == UInt16(S_IFDIR) else { return }
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil,
            errorHandler: { child, error in onFailure(MetadataFailure(child, error)); return true })
        else { throw FileProblem("无法读取此目录。") }
        for case let child as URL in enumerator {
            do { try visit(child, statItem(child)) }
            catch { onFailure(MetadataFailure(child, error)) }
        }
    }

    private static func changePermissions(_ change: PermissionChange, reference: FileReference, at url: URL) throws {
        let type = try statItem(url).st_mode & UInt16(S_IFMT)
        guard type == UInt16(S_IFREG) || type == UInt16(S_IFDIR) else {
            throw FileProblem("此项目类型无法修改权限。")
        }
        let descriptor = url.withUnsafeFileSystemRepresentation { open($0!, O_EVTONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard descriptor >= 0 else { throw posixError(errno, url) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError(errno, url) }
        try reference.verifyIdentity(FileIdentity(info), at: url)
        guard info.st_mode & UInt16(S_IFMT) != UInt16(S_IFLNK) else { throw FileProblem("项目已更换为符号链接。") }
        let immutable = UInt32(UF_IMMUTABLE)
        let mode = info.st_mode & 0o7777
        let next = (mode | (change.enabledBits & 0o777)) & ~(change.disabledBits & 0o777)
        let isLocked = info.st_flags & immutable != 0
        let unlock = change.locked == false && isLocked
        if unlock { try setFlags(info.st_flags & ~immutable, descriptor: descriptor, at: url) }
        if mode != next, fchmod(descriptor, next) != 0 {
            let error = posixError(errno, url)
            if unlock { throw FileProblem("已解锁，权限修改失败 · \(error.localizedDescription)") }
            throw error
        }
        if change.locked == true && !isLocked {
            do { try setFlags(info.st_flags | immutable, descriptor: descriptor, at: url) }
            catch where mode != next {
                throw FileProblem("已修改权限，锁定失败 · \(error.localizedDescription)")
            }
        }
    }

    private static func setFlags(_ flags: UInt32, descriptor: Int32, at url: URL) throws {
        guard fchflags(descriptor, flags) == 0 else {
            throw posixError(errno, url)
        }
    }
}
