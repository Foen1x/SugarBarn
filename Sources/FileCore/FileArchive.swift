import CLibArchive
import Darwin
import Foundation

public enum ArchiveFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case zip = "ZIP", encryptedZIP = "加密 ZIP", tar = "TAR", sevenZip = "7z"
    public var id: Self { self }

    public var fileExtension: String {
        switch self {
        case .zip, .encryptedZIP: "zip"
        case .tar: "tar"
        case .sevenZip: "7z"
        }
    }
}

public enum FileArchive {
    private static let bufferSize = 256 * 1024

    public static func create(
        _ references: [FileReference], output: URL, format: ArchiveFormat, password: String,
        includeHidden: Bool, cancel: CancellationFlag, onFileBoundary: () -> Void = {},
        onProgress: (Int64) -> Void = { _ in }
    ) throws {
        guard !references.isEmpty, let writer = archive_write_new() else { throw FileProblem("无法创建归档。") }
        defer { archive_write_free(writer) }
        var complete = false

        switch format {
        case .zip, .encryptedZIP:
            try check(archive_write_set_format_zip(writer), archive: writer)
            if format == .encryptedZIP {
                guard !password.isEmpty, !password.contains("\0") else { throw FileProblem("请输入有效的归档密码。") }
                try check(archive_write_set_format_option(writer, "zip", "encryption", "aes256"), archive: writer)
                try check(archive_write_set_passphrase(writer, password), archive: writer)
            }
        case .tar: try check(archive_write_set_format_pax_restricted(writer), archive: writer)
        case .sevenZip: try check(archive_write_set_format_7zip(writer), archive: writer)
        }
        // Every output is first created exclusively in private staging.
        let descriptor = output.withUnsafeFileSystemRepresentation { open($0!, O_CREAT | O_EXCL | O_WRONLY, 0o600) }
        guard descriptor >= 0 else { throw posixError(errno, output) }
        defer {
            close(descriptor)
            if !complete { try? FileManager.default.removeItem(at: output) }
        }
        try check(archive_write_open_fd(writer, descriptor), archive: writer)
        let outputIdentity = try FileIdentity(output)
        var names: Set<String> = []
        var bytes: Int64 = 0
        for reference in references {
            try cancel.check()
            let source = try reference.resolve()
            if !includeHidden, try hidden(source) { continue }
            let name = uniqueName(source.lastPathComponent, known: &names)
            try append(source, as: name, to: writer, exclude: outputIdentity, includeHidden: includeHidden, cancel: cancel,
                       onFileBoundary: onFileBoundary) { count in
                bytes += count
                onProgress(bytes)
            }
            try reference.verify(source)
        }
        guard !names.isEmpty else { throw FileProblem("没有可归档的项目，请检查隐藏项设置。") }
        try cancel.check()
        try check(archive_write_close(writer), archive: writer)
        complete = true
    }

    public static func extract(
        _ reference: FileReference, into directory: URL, password: String,
        cancel: CancellationFlag, onFileBoundary: () -> Void = {}, onProgress: (Int64) -> Void = { _ in }
    ) throws -> [URL] {
        guard !password.contains("\0") else { throw FileProblem("归档密码无效。") }
        guard try FileIdentity(directory).directory,
              try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
            throw FileProblem("解压暂存目录必须为空。")
        }
        guard let absolute = directory.withUnsafeFileSystemRepresentation({ realpath($0!, nil) }) else {
            throw posixError(errno, directory)
        }
        let root = URL(fileURLWithPath: String(cString: absolute), isDirectory: true)
        free(absolute)
        let source = try reference.resolve()
        let descriptor = source.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard descriptor >= 0 else { throw posixError(errno, source) }
        defer { close(descriptor) }
        var information = stat()
        guard fstat(descriptor, &information) == 0, information.st_mode & UInt16(S_IFMT) == UInt16(S_IFREG) else {
            throw FileProblem("请选择一个可读取的归档文件。")
        }
        try reference.verifyIdentity(FileIdentity(information), at: source)

        guard let reader = archive_read_new() else { throw FileProblem("无法打开归档读取器。") }
        defer { archive_read_free(reader) }
        guard let disk = archive_write_disk_new() else { throw FileProblem("无法打开解压写入器。") }
        defer { archive_write_free(disk) }

        try check(archive_read_support_filter_all(reader), archive: reader)
        try check(archive_read_support_format_zip(reader), archive: reader)
        try check(archive_read_support_format_tar(reader), archive: reader)
        try check(archive_read_support_format_7zip(reader), archive: reader)
        if !password.isEmpty { try check(archive_read_add_passphrase(reader, password), archive: reader) }
        try check(archive_read_open_fd(reader, descriptor, bufferSize), archive: reader)
        let flags = ARCHIVE_EXTRACT_SECURE_SYMLINKS | ARCHIVE_EXTRACT_SECURE_NODOTDOT |
            ARCHIVE_EXTRACT_SAFE_WRITES | ARCHIVE_EXTRACT_TIME
        try check(archive_write_disk_set_options(disk, Int32(flags)), archive: disk)

        var bytes: Int64 = 0
        var entries = Set<String>()
        var stagedDirectories: [FileIdentityKey: String] = [:]
        while true {
            try cancel.check()
            var rawEntry: OpaquePointer?
            let code = archive_read_next_header(reader, &rawEntry)
            if code == ARCHIVE_EOF { break }
            try check(code, archive: reader)
            guard let entry = rawEntry else { throw FileProblem("无法读取归档条目。") }
            let components = try relativePath(archive_entry_pathname(entry))
            // TAR can contain a record for its root, whose attributes are unnecessary in staging.
            if components.isEmpty, archive_entry_filetype(entry) == UInt16(S_IFDIR) { continue }
            guard !components.isEmpty else { throw FileProblem("归档项没有有效名称。") }
            let relative = components.joined(separator: "/")
            if !entries.insert(relative).inserted, archive_entry_filetype(entry) != UInt16(S_IFDIR) {
                throw FileProblem("归档包含同名条目 · \(relative)")
            }
            let target = root.appendingPathComponent(relative)
            let type = archive_entry_filetype(entry)
            if type != UInt16(S_IFDIR) {
                onFileBoundary()
                try cancel.check()
            }
            try verifyDirectories(components.dropLast(), in: root, known: &stagedDirectories)
            if let existing = try FileIdentity.existing(target), type != UInt16(S_IFDIR) || !existing.directory {
                throw FileProblem("解压位置已含同名条目 · \(relative)")
            }
            if let rawLink = archive_entry_hardlink(entry) {
                let linkComponents = try relativePath(rawLink)
                guard !linkComponents.isEmpty else { throw FileProblem("归档中的硬链接路径无效。") }
                try verifyDirectories(linkComponents.dropLast(), in: root, known: &stagedDirectories)
                let link = root.appendingPathComponent(linkComponents.joined(separator: "/"))
                guard try FileIdentity(link).mode & UInt16(S_IFMT) == UInt16(S_IFREG) else {
                    throw FileProblem("归档中的硬链接目标不可用。")
                }
                archive_entry_set_hardlink(entry, link.path)
            } else if type != UInt16(S_IFREG) && type != UInt16(S_IFDIR) && type != UInt16(S_IFLNK) {
                throw FileProblem("归档包含不受支持的文件类型 · \(relative)")
            }
            archive_entry_set_pathname(entry, target.path)
            archive_entry_set_perm(entry, archive_entry_perm(entry) & 0o777)
            try check(archive_write_header(disk, entry), archive: disk)
            while true {
                try cancel.check()
                var data: UnsafeRawPointer?
                var length = 0
                var offset: Int64 = 0
                let read = archive_read_data_block(reader, &data, &length, &offset)
                if read == ARCHIVE_EOF { break }
                try check(read, archive: reader)
                guard archive_write_data_block(disk, data, length, offset) >= 0 else { throw issue(disk) }
                bytes += Int64(length)
                onProgress(bytes)
            }
            try check(archive_write_finish_entry(disk), archive: disk)
            let directories = type == UInt16(S_IFDIR) ? components[...] : components.dropLast()
            try verifyDirectories(directories, in: root, known: &stagedDirectories)
        }
        try check(archive_write_close(disk), archive: disk)
        try reference.verify(source)
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Reads regular ZIP files without extracting paths, permissions or links to disk.
    public static func readZIP(_ data: Data, maximumBytes: Int, maximumEntries: Int) throws -> [String: Data] {
        guard let reader = archive_read_new() else { throw FileProblem("无法打开 ZIP 读取器。") }
        defer { archive_read_free(reader) }
        try check(archive_read_support_format_zip(reader), archive: reader)
        return try data.withUnsafeBytes { input in
            try check(archive_read_open_memory(reader, input.baseAddress, input.count), archive: reader)
            var files: [String: Data] = [:]
            var names = Set<String>()
            var bytesRemaining = maximumBytes
            var entries = 0
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            while true {
                var entry: OpaquePointer?
                let code = archive_read_next_header(reader, &entry)
                if code == ARCHIVE_EOF { break }
                try check(code, archive: reader)
                guard let entry, entries < maximumEntries else { throw FileProblem("ZIP 条目数量超出限制。") }
                entries += 1
                let path = try relativePath(archive_entry_pathname(entry)).joined(separator: "/")
                let type = archive_entry_filetype(entry)
                guard archive_entry_hardlink(entry) == nil,
                      type == UInt16(S_IFREG) || type == UInt16(S_IFDIR),
                      !path.isEmpty, !path.contains("\\"),
                      names.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                    throw FileProblem("ZIP 包含无效、重复或非普通文件条目。")
                }
                if type == UInt16(S_IFDIR) { continue }
                let size = archive_entry_size(entry)
                guard size >= 0, size <= bytesRemaining else { throw FileProblem("ZIP 解压大小超出限制。") }
                var contents = Data()
                while true {
                    let count = buffer.withUnsafeMutableBytes { archive_read_data(reader, $0.baseAddress, $0.count) }
                    if count == 0 { break }
                    guard count > 0, count <= bytesRemaining, contents.count + count <= size else {
                        throw FileProblem("ZIP 条目损坏或解压大小超出限制。")
                    }
                    contents.append(contentsOf: buffer.prefix(count))
                    bytesRemaining -= count
                }
                guard contents.count == size else { throw FileProblem("ZIP 条目大小不符。") }
                files[path] = contents
            }
            return files
        }
    }

    private static func append(_ source: URL, as path: String, to writer: OpaquePointer, exclude: FileIdentity, includeHidden: Bool,
                               cancel: CancellationFlag, onFileBoundary: () -> Void, onProgress: (Int64) -> Void) throws {
        try cancel.check()
        var info = stat()
        guard source.withUnsafeFileSystemRepresentation({ lstat($0!, &info) }) == 0 else { throw posixError(errno, source) }
        if info.st_dev == exclude.device, info.st_ino == exclude.inode { return }
        guard let entry = archive_entry_new() else { throw FileProblem("无法创建归档条目。") }
        defer { archive_entry_free(entry) }
        archive_entry_copy_stat(entry, &info)
        archive_entry_set_pathname(entry, path)
        let type = info.st_mode & UInt16(S_IFMT)
        if type != UInt16(S_IFDIR) {
            onFileBoundary()
            try cancel.check()
        }
        switch type {
        case UInt16(S_IFDIR):
            archive_entry_set_size(entry, 0)
            try check(archive_write_header(writer, entry), archive: writer)
            try check(archive_write_finish_entry(writer), archive: writer)
            for child in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isHiddenKey]) {
                if !includeHidden, try hidden(child) { continue }
                try append(child, as: path + "/" + child.lastPathComponent, to: writer, exclude: exclude,
                           includeHidden: includeHidden, cancel: cancel, onFileBoundary: onFileBoundary, onProgress: onProgress)
            }
        case UInt16(S_IFLNK):
            archive_entry_set_size(entry, 0)
            archive_entry_set_symlink(entry, try FileManager.default.destinationOfSymbolicLink(atPath: source.path))
            try check(archive_write_header(writer, entry), archive: writer)
            try check(archive_write_finish_entry(writer), archive: writer)
        case UInt16(S_IFREG):
            try check(archive_write_header(writer, entry), archive: writer)
            try writeContents(source, info: info, writer: writer, cancel: cancel, onProgress: onProgress)
            try check(archive_write_finish_entry(writer), archive: writer)
        default:
            throw FileProblem("无法归档此文件类型 · \(source.path)")
        }
    }

    private static func writeContents(_ source: URL, info: stat, writer: OpaquePointer, cancel: CancellationFlag,
                                      onProgress: (Int64) -> Void) throws {
        let descriptor = source.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard descriptor >= 0 else { throw posixError(errno, source) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
              opened.st_mode == info.st_mode, opened.st_size == info.st_size else {
            throw FileProblem("归档前来源已变更 · \(source.path)")
        }
        while let data = try handle.read(upToCount: bufferSize), !data.isEmpty {
            try cancel.check()
            let count = data.withUnsafeBytes { archive_write_data(writer, $0.baseAddress, $0.count) }
            guard count == data.count else { throw issue(writer) }
            onProgress(Int64(count))
        }
        guard fstat(descriptor, &opened) == 0, opened.st_size == info.st_size,
              opened.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              opened.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else {
            throw FileProblem("归档期间来源已变更 · \(source.path)")
        }
    }

    private static func relativePath(_ raw: UnsafePointer<CChar>?) throws -> [String] {
        guard let raw, let name = String(validatingUTF8: raw), !name.hasPrefix("/") else {
            throw FileProblem("归档包含绝对路径或无法识别的路径。")
        }
        let components = name.split(separator: "/").map(String.init).filter { $0 != "." }
        guard !components.contains("..") else { throw FileProblem("归档包含超出解压范围的路径。") }
        return components
    }

    private static func verifyDirectories(_ components: ArraySlice<String>, in root: URL, known: inout [FileIdentityKey: String]) throws {
        var directory = root
        var path: [String] = []
        for component in components {
            directory.appendPathComponent(component, isDirectory: true)
            path.append(component)
            guard let identity = try FileIdentity.existing(directory) else { continue }
            guard identity.directory else { throw FileProblem("归档条目不能通过链接或文件写入子目录 · \(component)") }
            // Directory modification times change as their entries are extracted.
            let key = FileIdentityKey(identity)
            let relative = path.joined(separator: "/")
            if let previous = known[key], previous != relative {
                throw FileProblem("归档目录在目标卷上重名 · \(previous) · \(relative)")
            }
            known[key] = relative
        }
    }

    private struct FileIdentityKey: Hashable {
        let device: Int32
        let inode: UInt64
        init(_ identity: FileIdentity) { device = identity.device; inode = identity.inode }
    }

    private static func uniqueName(_ name: String, known: inout Set<String>) -> String {
        var candidate = name
        var index = 2
        let original = name as NSString
        while !known.insert(candidate.precomposedStringWithCanonicalMapping.lowercased()).inserted {
            candidate = "\(original.deletingPathExtension) \(index)"
            if !original.pathExtension.isEmpty { candidate += "." + original.pathExtension }
            index += 1
        }
        return candidate
    }

    private static func hidden(_ url: URL) throws -> Bool {
        if url.lastPathComponent.hasPrefix(".") { return true }
        return try url.resourceValues(forKeys: [.isHiddenKey]).isHidden == true
    }

    private static func check(_ result: Int32, archive: OpaquePointer) throws {
        if result != ARCHIVE_OK { throw issue(archive) }
    }

    private static func issue(_ archive: OpaquePointer) -> FileProblem {
        FileProblem(archive_error_string(archive).map { String(cString: $0) } ?? "归档处理失败。")
    }
}
