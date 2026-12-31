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
    private let numbers: [DetailColumn: Double]

    init(entry: FileEntry, columns: Set<DetailColumn>) {
        let url = entry.url
        var values: [DetailColumn: String] = [:]
        var numbers: [DetailColumn: Double] = [:]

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
            numbers[.created] = resources.creationDate?.timeIntervalSinceReferenceDate
            numbers[.accessed] = resources.contentAccessDate?.timeIntervalSinceReferenceDate
            numbers[.added] = resources.addedToDirectoryDate?.timeIntervalSinceReferenceDate
            numbers[.allocated] = resources.totalFileAllocatedSize.map(Double.init)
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
                case let date as Date:
                    values[column] = date.formatted(date: .numeric, time: .shortened)
                    numbers[column] = date.timeIntervalSinceReferenceDate
                case let string as String where !string.isEmpty: values[column] = string
                case let number as NSNumber:
                    values[column] = number.stringValue
                    numbers[column] = number.doubleValue
                default: break
                }
            }
        }
        if columns.contains(.comment), values[.comment] == nil {
            values[.comment] = Self.finderComment(at: url)
        }

        self.values = values
        self.numbers = numbers
    }

    func numericValue(for column: DetailColumn) -> Double? { numbers[column] }

    static func order(_ entries: [FileEntry], by column: DetailColumn, ascending: Bool,
                      cancel: CancellationFlag? = nil) -> [FileEntry] {
        guard entries.count > 1 else { return entries }
        let keys = entries.map { entry -> (number: Double?, text: String) in
            guard cancel?.isCancelled != true else { return (nil, "") }
            switch column {
            case .fileExtension: return (nil, entry.url.pathExtension)
            case .parent: return (nil, entry.url.deletingLastPathComponent().lastPathComponent)
            case .path: return (nil, entry.url.path)
            default:
                let metadata = FileDetailCache.shared.fields(entry, columns: [column], cancel: cancel)[column]
                return (metadata?.number, metadata?.value ?? "")
            }
        }
        return entries.indices.sorted { lhs, rhs in
            let left = entries[lhs], right = entries[rhs]
            if left.browsable != right.browsable { return left.browsable }
            var comparison: ComparisonResult
            switch (keys[lhs].number, keys[rhs].number) {
            case let (a?, b?): comparison = a == b ? .orderedSame : a < b ? .orderedAscending : .orderedDescending
            case (nil, nil): comparison = keys[lhs].text.localizedStandardCompare(keys[rhs].text)
            case (nil, _): comparison = .orderedAscending
            case (_, nil): comparison = .orderedDescending
            }
            if comparison == .orderedSame { comparison = left.name.localizedStandardCompare(right.name) }
            if comparison == .orderedSame { return left.id < right.id }
            return ascending ? comparison == .orderedAscending : comparison == .orderedDescending
        }.map { entries[$0] }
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

final class FileDetailCache: @unchecked Sendable {
    static let shared = FileDetailCache()

    struct Field: Sendable {
        let value: String?
        let number: Double?
        var cost: Int { 96 + (value?.utf8.count ?? 0) }
    }

    private struct Key: Hashable {
        let path: String
        let size: Int
        let modified: Date?
        let directory: Bool
        let type: String?

        init(_ entry: FileEntry) {
            path = entry.id
            size = entry.size
            modified = entry.modified
            directory = entry.isDirectory
            type = entry.contentType?.identifier
        }
    }

    private final class Record {
        let created = ContinuousClock.now
        var fields: [DetailColumn: Field] = [:]
        var loading = Set<DetailColumn>()
        var used: UInt64 = 0
        var cost = 0
    }

    private let lock = NSCondition()
    private var records: [Key: Record] = [:]
    private var use: UInt64 = 0
    private var bytes = 0

    func cached(_ entry: FileEntry, columns: Set<DetailColumn>) -> [DetailColumn: Field]? {
        lock.lock()
        defer { lock.unlock() }
        guard let record = records[Key(entry)], record.created.duration(to: .now) < .seconds(60),
              columns.isSubset(of: record.fields.keys) else { return nil }
        touch(record)
        return record.fields
    }

    func fields(_ entry: FileEntry, columns: Set<DetailColumn>, cancel: CancellationFlag? = nil) -> [DetailColumn: Field] {
        let key = Key(entry)
        lock.lock()
        defer { lock.unlock() }
        if let old = records[key], old.created.duration(to: .now) >= .seconds(60), old.loading.isEmpty {
            remove(key)
        }
        let record = records[key] ?? Record()
        records[key] = record
        touch(record)
        while cancel?.isCancelled != true, records[key] === record {
            let needed = columns.subtracting(record.fields.keys)
            if needed.isEmpty { return record.fields }
            let missing = needed.subtracting(record.loading)
            if missing.isEmpty {
                _ = lock.wait(until: Date(timeIntervalSinceNow: 0.1))
                continue
            }
            record.loading.formUnion(missing)
            lock.unlock()
            let identity = try? FileIdentity(entry.url)
            let details = FileDetailMetadata(entry: entry, columns: missing)
            let available = identity != nil && identity == (try? FileIdentity(entry.url))
            lock.lock()
            if records[key] === record, available {
                for column in missing {
                    let field = Field(value: details.values[column], number: details.numericValue(for: column))
                    record.fields[column] = field
                    let cost = field.cost + (record.cost == 0 ? key.path.utf8.count : 0)
                    record.cost += cost
                    bytes += cost
                }
                trim()
            } else if records[key] === record {
                remove(key)
            }
            record.loading.subtract(missing)
            lock.broadcast()
        }
        return [:]
    }

    func invalidate(paths: Set<String>, roots: Set<URL> = []) {
        lock.lock()
        defer { lock.unlock() }
        let scopes = roots.map(\.pathComponents)
        for key in records.keys where paths.contains(key.path)
            || scopes.contains(where: { (key.path as NSString).pathComponents.starts(with: $0) }) {
            remove(key)
        }
        lock.broadcast()
    }

    func invalidateApplications(type: String) {
        lock.lock()
        defer { lock.unlock() }
        for key in records.keys where key.type == type {
            guard let record = records[key] else { continue }
            if record.loading.contains(.application) { remove(key) }
            else if let field = record.fields.removeValue(forKey: .application) {
                record.cost -= field.cost
                bytes -= field.cost
            }
        }
        lock.broadcast()
    }

    private func touch(_ record: Record) {
        use &+= 1
        record.used = use
    }

    private func trim() {
        while records.count > 10_000 || bytes > 16 * 1024 * 1024 {
            guard let oldest = records.filter({ $0.value.loading.isEmpty }).min(by: { $0.value.used < $1.value.used }) else { return }
            remove(oldest.key)
        }
    }

    private func remove(_ key: Key) {
        if let old = records.removeValue(forKey: key) { bytes -= old.cost }
    }
}
