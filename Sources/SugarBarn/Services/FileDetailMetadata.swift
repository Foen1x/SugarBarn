import AppKit
import CoreServices
import Darwin
import FileCore

final class FileDetailMetadata: Sendable {
    private static let accountColumns: Set<DetailColumn> = [.owner, .group, .permissions]
    private static let spotlightKeys: [DetailColumn: String] = [
        .lastOpened: kMDItemLastUsedDate as String,
        .added: kMDItemDateAdded as String,
        .comment: kMDItemFinderComment as String,
        .version: kMDItemVersion as String,
        .summary: kMDItemDescription as String,
        .rating: kMDItemStarRating as String
    ]
    static let columns = accountColumns.union(spotlightKeys.keys).union([.label, .application, .created, .accessed, .tags, .allocated])

    let values: [DetailColumn: String]

    init(entry: FileEntry, columns: Set<DetailColumn>) {
        let url = entry.url
        var values: [DetailColumn: String] = [:]

        if !columns.isDisjoint(with: Self.accountColumns),
           let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) {
            values[.owner] = attributes[.ownerAccountName] as? String
                ?? (attributes[.ownerAccountID] as? NSNumber)?.stringValue
            values[.group] = attributes[.groupOwnerAccountName] as? String
                ?? (attributes[.groupOwnerAccountID] as? NSNumber)?.stringValue
            if let mode = attributes[.posixPermissions] as? NSNumber {
                values[.permissions] = String(format: "%04o", mode.uint32Value)
            }
        }

        var resourceKeys: Set<URLResourceKey> = []
        if columns.contains(.added) { resourceKeys.insert(.addedToDirectoryDateKey) }
        if columns.contains(.label) { resourceKeys.formUnion([.labelNumberKey, .localizedLabelKey]) }
        if columns.contains(.created) { resourceKeys.insert(.creationDateKey) }
        if columns.contains(.accessed) { resourceKeys.insert(.contentAccessDateKey) }
        if columns.contains(.tags) { resourceKeys.insert(.tagNamesKey) }
        if columns.contains(.allocated) { resourceKeys.insert(.totalFileAllocatedSizeKey) }
        if !resourceKeys.isEmpty, let resources = try? url.resourceValues(forKeys: resourceKeys) {
            let dateFormatter = DateFormatter()
            dateFormatter.dateStyle = .short
            dateFormatter.timeStyle = .short
            values[.created] = resources.creationDate.map { dateFormatter.string(from: $0) }
            values[.accessed] = resources.contentAccessDate.map { dateFormatter.string(from: $0) }
            if let tags = resources.tagNames, !tags.isEmpty { values[.tags] = tags.joined(separator: "、") }
            values[.allocated] = resources.totalFileAllocatedSize.map {
                ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
            }
            values[.added] = resources.addedToDirectoryDate?.formatted(date: .numeric, time: .shortened)
            if let label = resources.labelNumber, let color = Self.labelColors[label] {
                values[.label] = resources.localizedLabel ?? color
            }
        }

        if columns.contains(.application), !entry.browsable,
           let application = NSWorkspace.shared.urlForApplication(toOpen: url) {
            values[.application] = Bundle(url: application)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? application.deletingPathExtension().lastPathComponent
        }
        if columns.contains(.version), entry.isPackage, let bundle = Bundle(url: url) {
            values[.version] = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                ?? bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        }

        let requested = Self.spotlightKeys.filter { columns.contains($0.key) && values[$0.key] == nil }
        if !requested.isEmpty, let item = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL),
           let metadata = MDItemCopyAttributes(item, Array(requested.values) as CFArray) as? [String: Any] {
            for (column, key) in requested {
                switch metadata[key] {
                case let date as Date: values[column] = date.formatted(date: .numeric, time: .shortened)
                case let string as String where !string.isEmpty: values[column] = string
                case let number as NSNumber: values[column] = number.stringValue
                default: break
                }
            }
        }
        if columns.contains(.comment), values[.comment] == nil {
            values[.comment] = Self.finderComment(at: url)
        }

        self.values = values
    }

    private static func finderComment(at url: URL) -> String? {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return nil }
            let name = "com.apple.metadata:kMDItemFinderComment"
            let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard size > 0 else { return nil }
            var data = Data(count: size)
            let read = data.withUnsafeMutableBytes { buffer in
                getxattr(path, name, buffer.baseAddress, buffer.count, 0, XATTR_NOFOLLOW)
            }
            guard read == size else { return nil }
            return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? String
        }
    }

    private static let labelColors = [1: "灰色", 2: "绿色", 3: "紫色", 4: "蓝色", 5: "黄色", 6: "红色", 7: "橙色"]
}
