import Darwin
import Foundation

public enum TransferKind: String, Codable, Sendable {
    case copy, move
    public var title: String { self == .copy ? "复制" : "移动" }
}

public enum ConflictChoice: Sendable {
    case skip, keepBoth, replace, cancel
}

public struct TransferConflict: Sendable {
    public let source: FileEntry
    public let target: FileEntry
    public let sourceIdentity: FileIdentity
    public let targetIdentity: FileIdentity
    public var canReplace: Bool {
        !source.isDirectory && !targetIdentity.directory && !source.isPackage && !target.isPackage
            && !sourceIdentity.sameObject(as: targetIdentity)
    }
}

public struct UndoRecord: Sendable {
    public let original: URL
    public let current: URL
    public let identity: FileIdentity
    public let originalParent: FileIdentity
    public let originalVolume: VolumeReference
    public let currentVolume: VolumeReference
}

public struct TransferResult: Sendable {
    public let destination: URL
    public let undo: UndoRecord?
    public let warning: String?
}

public enum TransferOutcome: Sendable {
    case conflict(TransferConflict)
    case skipped
    case finished(TransferResult)
}

private final class CopyContext {
    let cancel: CancellationFlag
    let progress: (Int64) -> Void
    let boundary: () -> Void
    var completed: Int64 = 0
    var lastBytes: Int64 = 0
    var lastUpdate = ProcessInfo.processInfo.systemUptime

    init(cancel: CancellationFlag, progress: @escaping (Int64) -> Void, boundary: @escaping () -> Void) {
        self.cancel = cancel
        self.progress = progress
        self.boundary = boundary
    }
}

private let copyCallback: copyfile_callback_t = { what, stage, state, _, _, pointer in
    guard let pointer else { return COPYFILE_CONTINUE }
    let context = Unmanaged<CopyContext>.fromOpaque(pointer).takeUnretainedValue()
    // Continuing after a failed write can make copyfile retry the same offset.
    if context.cancel.isCancelled || stage == COPYFILE_ERR { return COPYFILE_QUIT }
    if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_START {
        context.boundary()
        if context.cancel.isCancelled { return COPYFILE_QUIT }
    }
    if what == COPYFILE_COPY_DATA {
        var count: off_t = 0
        if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &count) == 0 {
            if count < context.lastBytes { context.completed += context.lastBytes }
            context.lastBytes = count
            let now = ProcessInfo.processInfo.systemUptime
            if now - context.lastUpdate > 0.10 || stage == COPYFILE_FINISH {
                context.lastUpdate = now
                context.progress(context.completed + count)
            }
        }
    }
    return COPYFILE_CONTINUE
}

public enum FileOperations {
    public static func destinationAllowed(source: URL, directory: URL) throws {
        let identity = try FileIdentity(source)
        let base = source.resolvingSymlinksInPath().standardizedFileURL
        var ancestor = directory.resolvingSymlinksInPath().standardizedFileURL
        guard identity.directory else { return }
        while true {
            if ancestor.path == base.path || (try? FileIdentity(ancestor, follow: true))?.sameObject(as: identity) == true {
                throw FileProblem("不能把文件夹传输到自身或其子目录。")
            }
            guard ancestor.path != "/" else { break }
            ancestor.deleteLastPathComponent()
        }
    }

    public static func defaultKind(sources: [URL], target: URL) -> TransferKind {
        guard let targetID = try? FileIdentity(target, follow: true) else { return .copy }
        return sources.allSatisfy { (try? FileIdentity($0))?.device == targetID.device } ? .move : .copy
    }

    public static func validatedName(_ name: String) throws -> String {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw FileProblem("请输入有效的文件名。")
        }
        return name
    }

    public static func create(in directory: URL, name: String, isDirectory: Bool) throws -> URL {
        let url = directory.appendingPathComponent(try validatedName(name), isDirectory: isDirectory)
        if isDirectory {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        } else {
            let fd = url.withUnsafeFileSystemRepresentation { open($0!, O_WRONLY | O_CREAT | O_EXCL, 0o666) }
            guard fd >= 0 else { throw posixError(errno, url) }
            close(fd)
        }
        return url
    }

    public static func createDirectories(below reference: FileReference, components: [String]) throws -> URL {
        let base = try reference.resolve().resolvingSymlinksInPath()
        let names = try components.map(validatedName)
        let expected = try FileIdentity(base)
        var descriptor = base.withUnsafeFileSystemRepresentation { open($0!, O_SEARCH | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { throw posixError(errno, base) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, FileIdentity(info).sameObject(as: expected) else {
            throw FileProblem("目标父目录已变更。")
        }
        try reference.verify(base)
        var current = base
        for name in names {
            current.appendPathComponent(name, isDirectory: true)
            if mkdirat(descriptor, name, 0o777) != 0, errno != EEXIST { throw posixError(errno, current) }
            let child = openat(descriptor, name, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw posixError(errno, current) }
            close(descriptor)
            descriptor = child
        }
        guard fstat(descriptor, &info) == 0, try FileIdentity(current).sameObject(as: FileIdentity(info)) else {
            throw FileProblem("目标目录在创建期间已移动。")
        }
        return current
    }

    public static func rename(_ source: URL, name: String, expected: FileIdentity? = nil) throws -> UndoRecord? {
        let parent = source.deletingLastPathComponent()
        let destination = parent.appendingPathComponent(try validatedName(name))
        guard destination.path != source.path else { return nil }
        let identity = try FileIdentity(source)
        if let expected, identity != expected { throw FileProblem("预览后待重命名的项目已变更。") }
        let parentIdentity = try FileIdentity(parent, follow: true)
        let volume = try VolumeReference(source)
        if (try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames != true,
           try FileIdentity.existing(destination)?.sameObject(as: identity) == true,
           source.lastPathComponent.compare(destination.lastPathComponent, options: [.caseInsensitive, .literal]) == .orderedSame {
            try renameItem(source, destination, flags: 0)
        } else {
            try renameItem(source, destination, flags: UInt32(RENAME_EXCL))
        }
        return try undoRecord(source, destination, parentIdentity, volume)
    }

    public static func trash(_ source: URL, expected: FileIdentity? = nil) throws -> UndoRecord {
        let identity = try FileIdentity(source)
        if let expected, identity != expected { throw FileProblem("预览后待移入废纸篓的项目已变更。") }
        let parent = try FileIdentity(source.deletingLastPathComponent(), follow: true)
        let volume = try VolumeReference(source)
        var result: NSURL?
        try FileManager.default.trashItem(at: source, resultingItemURL: &result)
        guard let current = result as URL? else {
            throw FileProblem("已移入系统废纸篓，但系统没有返回恢复路径。")
        }
        let record = try undoRecord(source, current, parent, volume)
        guard record.identity.sameObject(as: identity) || record.identity.size == identity.size else {
            throw FileProblem("已移入废纸篓，但无法确认恢复对象。")
        }
        return record
    }

    public static func isCaseOnlyRename(_ source: URL, to destination: URL) -> Bool {
        source.path != destination.path &&
            source.deletingLastPathComponent().path == destination.deletingLastPathComponent().path &&
            source.lastPathComponent.compare(destination.lastPathComponent, options: [.caseInsensitive, .literal]) == .orderedSame
    }

    public static func restore(
        _ record: UndoRecord, alternate: URL? = nil, cancel: CancellationFlag = CancellationFlag()
    ) throws -> URL {
        guard let current = record.currentVolume.resolve(record.current), try FileIdentity(current) == record.identity else {
            throw FileProblem("文件已修改或替换，无法撤销 \(record.current.lastPathComponent)。")
        }
        guard let original = alternate ?? record.originalVolume.resolve(record.original) else {
            throw FileProblem("原位置的磁盘未连接。")
        }
        let parent = original.deletingLastPathComponent()
        if alternate == nil, !(try FileIdentity(parent, follow: true)).sameObject(as: record.originalParent) {
            throw FileProblem("原位置已经变更，无法安全恢复。")
        }
        if isCaseOnlyRename(current, to: original),
           try FileIdentity.existing(original)?.sameObject(as: record.identity) == true {
            try cancel.check()
            try renameItem(current, original, flags: 0)
            return original
        }
        let outcome = try transfer(current, to: parent, name: original.lastPathComponent, kind: .move,
                                   targetVolume: try VolumeReference(parent), cancel: cancel)
        guard case .finished(let result) = outcome else { throw FileProblem("恢复位置已存在同名项目。") }
        if let warning = result.warning { throw FileProblem(warning) }
        return result.destination
    }

    public static func transfer(
        _ source: URL, to directory: URL, name: String? = nil, kind: TransferKind,
        targetVolume: VolumeReference, cancel: CancellationFlag, choice: ConflictChoice? = nil,
        expectedTarget: FileIdentity? = nil, expectedSource: FileIdentity? = nil,
        onFileBoundary: @escaping () -> Void = {},
        onTemporaryPath: (URL, Bool) -> Void = { _, _ in },
        onProgress: @escaping (Int64) -> Void = { _ in }
    ) throws -> TransferOutcome {
        try cancel.check()
        guard try VolumeReference(directory) == targetVolume else {
            throw FileProblem("目标卷「\(targetVolume.name)」已断开或已更换。")
        }
        try destinationAllowed(source: source, directory: directory)
        let sourceIdentity = try FileIdentity(source)
        if let expectedSource, sourceIdentity != expectedSource { throw FileProblem("预览后来源已变更。") }
        let targetDirectoryIdentity = try FileIdentity(directory, follow: true)
        let originalParent = try FileIdentity(source.deletingLastPathComponent(), follow: true)
        let sourceVolume = try VolumeReference(source.deletingLastPathComponent())
        var destination = directory.appendingPathComponent(try validatedName(name ?? source.lastPathComponent))
        var replaced: FileIdentity?
        if let existing = try FileIdentity.existing(destination) {
            let conflict = try TransferConflict(source: FileEntry(source), target: FileEntry(destination),
                                                sourceIdentity: sourceIdentity, targetIdentity: existing)
            switch choice {
            case .skip: return .skipped
            case .cancel: throw CancellationError()
            case .keepBoth: destination = try uniqueURL(destination, directory: sourceIdentity.directory && !conflict.source.isPackage)
            case .replace:
                guard expectedTarget == existing else { return .conflict(conflict) }
                guard conflict.canReplace else {
                    throw FileProblem("此同名项目不能替换，请选择保留两份或跳过。")
                }
                replaced = existing
            case nil: return .conflict(conflict)
            }
        }
        if choice == .replace, replaced == nil, expectedTarget != nil {
            throw FileProblem("同名项目已被移除，请重新发起传输。")
        }

        if kind == .move, sourceIdentity.device == targetDirectoryIdentity.device, replaced == nil {
            try validateDestination(directory, identity: targetDirectoryIdentity, volume: targetVolume)
            try cancel.check()
            guard try FileIdentity(source) == sourceIdentity else { throw FileProblem("来源已变更。") }
            try renameItem(source, destination, flags: UInt32(RENAME_EXCL))
            let undo = try? undoRecord(source, destination, originalParent, sourceVolume)
            return .finished(.init(destination: destination, undo: undo, warning: nil))
        }

        // Stage on the destination volume so the final publish is a single rename.
        let staging = directory.appendingPathComponent(".sugarbarn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        onTemporaryPath(staging, true)
        defer { onTemporaryPath(staging, false) }
        let stagingID = try FileIdentity(staging)
        var keepStaging = false
        defer {
            if !keepStaging && (try? FileIdentity(staging))?.sameObject(as: stagingID) == true {
                try? FileManager.default.removeItem(at: staging)
            }
        }
        let temporary = staging.appendingPathComponent("item")
        try copy(source, temporary, cancel: cancel, onFileBoundary: onFileBoundary, onProgress: onProgress)
        try cancel.check()
        try validateDestination(directory, identity: targetDirectoryIdentity, volume: targetVolume)
        guard try FileIdentity(source) == sourceIdentity else { throw FileProblem("复制期间来源已变更，原件已保留。") }
        if let replaced {
            guard try FileIdentity.existing(destination) == replaced else {
                throw FileProblem("同名项目已变更，请重试并重新确认。")
            }
            let staged = try FileIdentity(temporary)
            try renameItem(temporary, destination, flags: UInt32(RENAME_SWAP))
            if (try? FileIdentity(temporary)) != replaced {
                keepStaging = true
                if (try? FileIdentity(destination)) == staged,
                   (try? renameItem(temporary, destination, flags: UInt32(RENAME_SWAP))) != nil {
                    keepStaging = false
                    throw FileProblem("发布期间目标发生变更，已保留目标，请重新确认。")
                }
                throw FileProblem("发布期间目标发生变更，原件仍在，旧目标保留于 \(temporary.path)。")
            }
        } else {
            try renameItem(temporary, destination, flags: UInt32(RENAME_EXCL))
        }

        if kind == .move {
            do {
                try validateDestination(directory, identity: targetDirectoryIdentity, volume: targetVolume)
                guard try FileIdentity(source) == sourceIdentity else {
                    throw FileProblem("来源已变更。")
                }
                // One atomic rename removes the original path only after target publication.
                let sourceStaging = source.deletingLastPathComponent()
                    .appendingPathComponent(".sugarbarn-moved-\(UUID().uuidString)")
                try renameItem(source, sourceStaging, flags: UInt32(RENAME_EXCL))
                onTemporaryPath(sourceStaging, true)
                defer { onTemporaryPath(sourceStaging, false) }
                do {
                    try FileManager.default.removeItem(at: sourceStaging)
                } catch {
                    return .finished(.init(destination: destination, undo: nil,
                                           warning: "目标已提交。清理来源临时项目失败 · \(sourceStaging.path) · \(error.localizedDescription)"))
                }
            } catch {
                return .finished(.init(destination: destination, undo: nil,
                                       warning: "目标已提交，来源仍保留 · \(error.localizedDescription)"))
            }
            let undo = replaced == nil ? try? undoRecord(source, destination, originalParent, sourceVolume) : nil
            return .finished(.init(destination: destination, undo: undo, warning: nil))
        }
        return .finished(.init(destination: destination, undo: nil, warning: nil))
    }

    private static func copy(_ source: URL, _ target: URL, cancel: CancellationFlag,
                             onFileBoundary: @escaping () -> Void,
                             onProgress: @escaping (Int64) -> Void) throws {
        guard let state = copyfile_state_alloc() else { throw FileProblem("无法初始化文件复制。") }
        defer { copyfile_state_free(state) }
        let context = CopyContext(cancel: cancel, progress: onProgress, boundary: onFileBoundary)
        let pointer = Unmanaged.passUnretained(context).toOpaque()
        let callback = unsafeBitCast(copyCallback, to: UnsafeRawPointer.self)
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), pointer) == 0,
              copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), callback) == 0 else {
            throw posixError(errno, source)
        }
        let flags = UInt32(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW_SRC | COPYFILE_EXCL)
        let result = withExtendedLifetime(context) {
            source.withUnsafeFileSystemRepresentation { from in
                target.withUnsafeFileSystemRepresentation { to in copyfile(from, to, state, flags) }
            }
        }
        let error = errno
        try cancel.check()
        guard result == 0 else { throw posixError(error, target) }
    }

    private static func uniqueURL(_ requested: URL, directory: Bool) throws -> URL {
        let ext = directory ? "" : requested.pathExtension
        let base = ext.isEmpty ? requested.lastPathComponent : requested.deletingPathExtension().lastPathComponent
        let parent = requested.deletingLastPathComponent()
        for number in 2...10_000 {
            let name = "\(base) (\(number))" + (ext.isEmpty ? "" : ".\(ext)")
            let result = parent.appendingPathComponent(name)
            if try FileIdentity.existing(result) == nil { return result }
        }
        throw FileProblem("可用的同名副本名称已用完。")
    }

    private static func validateDestination(_ directory: URL, identity: FileIdentity, volume: VolumeReference) throws {
        guard try VolumeReference(directory) == volume,
              try FileIdentity(directory, follow: true).sameObject(as: identity) else {
            throw FileProblem("目标目录或卷已变更，请重新连接「\(volume.name)」。")
        }
    }

    private static func undoRecord(_ original: URL, _ current: URL,
                                   _ parent: FileIdentity, _ volume: VolumeReference) throws -> UndoRecord {
        try UndoRecord(original: original, current: current, identity: FileIdentity(current),
                       originalParent: parent, originalVolume: volume,
                       currentVolume: VolumeReference(current.deletingLastPathComponent()))
    }

    private static func renameItem(_ source: URL, _ destination: URL, flags: UInt32) throws {
        let result = source.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to in renamex_np(from, to, flags) }
        }
        guard result == 0 else { throw posixError(errno, destination) }
    }
}
