import Darwin
import Foundation
import PDFKit
import UniformTypeIdentifiers

public struct AdvancedSearch: Codable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Codable, Identifiable, Sendable {
        case any = "所有类型", folder = "文件夹", document = "文稿", text = "纯文本"
        case pdf = "PDF", image = "图片", audio = "音频", video = "视频", archive = "归档"
        public var id: Self { self }

        fileprivate func matches(_ entry: FileEntry, type: UTType?) -> Bool {
            switch self {
            case .any: true
            case .folder: entry.browsable
            case .document: type?.conforms(to: .content) == true && type?.conforms(to: .audiovisualContent) != true
                && type?.conforms(to: .image) != true && !entry.isDirectory
            case .text: type?.conforms(to: .text) == true && !entry.isDirectory
            case .pdf: type?.conforms(to: .pdf) == true
            case .image: type?.conforms(to: .image) == true
            case .audio: type?.conforms(to: .audio) == true
            case .video: type?.conforms(to: .movie) == true
            case .archive: type?.conforms(to: .archive) == true
            }
        }
    }

    public var name = ""
    public var kind = Kind.any
    public var minimumSize: Int64?
    public var maximumSize: Int64?
    public var modifiedFrom: Date?
    public var modifiedBefore: Date?
    public var tag = ""
    public var content = ""

    public init() {}

    public static let contentLimit = 16 * 1024 * 1024
    public static let pdfPageLimit = 200
    public static let scopeDescription = "现场扫描所选目录及子目录，受读取权限与隐藏项设置限制。链接和应用包内部不在扫描范围。"
    public static let contentDescription = "内容支持纯文本和带文字的 PDF。仅读取已下载、最多 16 MiB 的文件，PDF 搜索前 200 页。"

    fileprivate func matches(_ entry: FileEntry, cancel: CancellationFlag) throws -> Bool {
        let query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.isEmpty || DirectoryReader.matches(entry.name, query: query) else { return false }
        if minimumSize != nil || maximumSize != nil {
            guard !entry.isDirectory, entry.size >= (minimumSize ?? 0), entry.size <= (maximumSize ?? .max) else { return false }
        }
        if modifiedFrom != nil || modifiedBefore != nil {
            guard let modified = entry.modified, modified >= (modifiedFrom ?? .distantPast),
                  modified < (modifiedBefore ?? .distantFuture) else { return false }
        }

        let tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tag.isEmpty {
            let tags = try entry.url.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
            guard tags.contains(where: { $0.compare(tag, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame }) else { return false }
        }

        let content = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let type = (kind == .any || kind == .folder) && content.isEmpty ? nil :
            try entry.url.resourceValues(forKeys: [.contentTypeKey]).contentType
        guard kind.matches(entry, type: type) else { return false }
        guard !content.isEmpty else { return true }
        guard !entry.isDirectory, !entry.isAlias, !entry.isLink, entry.size <= Self.contentLimit,
              let type, type.conforms(to: .text) || type.conforms(to: .pdf) else { return false }
        let cloud = try entry.url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if cloud.isUbiquitousItem == true,
           cloud.ubiquitousItemDownloadingStatus != .current && cloud.ubiquitousItemDownloadingStatus != .downloaded {
            return false
        }
        guard let handle = try openLocalFile(entry.url) else { return false }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.contentLimit + 1) ?? Data()
        try cancel.check()
        guard data.count <= Self.contentLimit else { return false }
        if type.conforms(to: .pdf) {
            guard let document = PDFDocument(data: data), !document.isLocked else { return false }
            for index in 0..<min(document.pageCount, Self.pdfPageLimit) {
                try cancel.check()
                if let text = document.page(at: index)?.string, DirectoryReader.matches(text, query: content) { return true }
            }
            return false
        }
        let text = String(data: data, encoding: .utf8)
            ?? (data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) ? String(data: data, encoding: .utf16) : nil)
        return text.map { DirectoryReader.matches($0, query: content) } ?? false
    }

    private func openLocalFile(_ url: URL) throws -> FileHandle? {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0!, &info) }) == 0 else {
            throw posixError(errno, url)
        }
        guard info.st_mode & UInt16(S_IFMT) == UInt16(S_IFREG),
              info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let descriptor = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard descriptor >= 0 else { throw posixError(errno, url) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, opened.st_dev == info.st_dev,
              opened.st_ino == info.st_ino, opened.st_flags & UInt32(SF_DATALESS) == 0 else {
            close(descriptor)
            return nil
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
}

extension DirectoryReader {
    public static func search(
        in directory: URL, criteria: AdvancedSearch, showHidden: Bool, cancel: CancellationFlag, includeDetailMetadata: Bool = true,
        onBatch: ([FileEntry], Int) -> Void
    ) throws -> Int {
        try scan(in: directory, showHidden: showHidden, cancel: cancel, includeDetailMetadata: includeDetailMetadata, onBatch: onBatch) { entry in
            try criteria.matches(entry, cancel: cancel)
        }
    }
}
