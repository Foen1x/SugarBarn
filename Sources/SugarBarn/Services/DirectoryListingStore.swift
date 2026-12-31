import Darwin
import FileCore
import Foundation

struct DirectorySnapshot: Sendable {
    let entries: [FileEntry]
    let identity: FileIdentity
    let version: UUID
    let validated: ContinuousClock.Instant
    let cost: Int

    init(entries: [FileEntry], identity: FileIdentity, version: UUID = UUID()) {
        self.entries = entries
        self.identity = identity
        self.version = version
        validated = .now
        cost = entries.reduce(0) { $0 + 320 + $1.id.utf8.count * 2 + $1.type.utf8.count }
    }
}

@MainActor
final class DirectoryListingStore {
    static let shared = DirectoryListingStore()

    enum Scope: Hashable, Sendable { case listing, folders }
    typealias Reader = @Sendable (URL, Bool, Scope, CancellationFlag, (([FileEntry]) -> Void)?) throws -> [FileEntry]

    struct Limits {
        var directories = 128
        var entries = 100_000
        var bytes = 96 * 1024 * 1024
    }

    private struct Key: Hashable, Sendable {
        let path: String
        let volume: String?
        let device: Int32
        let inode: UInt64
        let birthSeconds: Int
        let birthNanos: Int
        let hidden: Bool
        let scope: Scope
    }

    private struct Source: Sendable {
        let root: DirectoryEventRoot
        let identity: FileIdentity
        let key: Key
        let local: Bool

        init(_ url: URL, hidden: Bool, scope: Scope) throws {
            let identity = try FileIdentity(url, follow: true)
            guard let root = DirectoryEventRoot(url) else { throw FileProblem("无法访问目录 · \(url.path)") }
            guard identity.directory else { throw FileProblem("位置不是目录 · \(url.path)") }
            let volume = try root.physical.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsLocalKey])
            self.root = root
            self.identity = identity
            local = volume.volumeIsLocal == true && volume.volumeUUIDString != nil
            key = Key(path: root.physical.path, volume: volume.volumeUUIDString, device: identity.device,
                      inode: identity.inode, birthSeconds: identity.birthSeconds, birthNanos: identity.birthNanos,
                      hidden: hidden, scope: scope)
            try verify(root.physical)
        }

        func verify(_ url: URL) throws {
            try DirectoryEventRoot.verify(url, matches: identity)
        }
    }

    private struct Record {
        let snapshot: DirectorySnapshot
        var accessed: UInt64
        var dirty: Bool
        var pending = DirectoryChange()
    }

    private struct Observer {
        let preview: (([FileEntry]) -> Void)?
        let continuation: CheckedContinuation<DirectorySnapshot, Error>
    }

    private final class Read {
        let id = UUID()
        let cancel = CancellationFlag()
        var observers: [UUID: Observer] = [:]
        var change = DirectoryChange()
        var latestPreview: [FileEntry] = []
        var attempt = UUID()
    }

    private let limits: Limits
    private let reader: Reader
    private let didSubscribe: (Int) -> Void
    private var records: [Key: Record] = [:]
    private var reads: [Key: Read] = [:]
    private var use: UInt64 = 0
    private var entryCount = 0
    private var bytes = 0
    private var watchers: [String: Int] = [:]
    private var aliases: [URL: DirectoryEventRoot] = [:]
    private var aliasUses: [URL: Int] = [:]
    private var pressure: DispatchSourceMemoryPressure?
    private var subscription: DirectoryChanges.Subscription?

    init(limits: Limits = Limits(), didSubscribe: @escaping (Int) -> Void = { _ in },
         reader: @escaping Reader = { url, hidden, scope, flag, preview in
        switch scope {
        case .listing:
            var missing: Set<URL> = []
            var entries = try DirectoryReader.entries(in: url, showHidden: hidden, cancel: flag, includeDetailMetadata: false,
                                                      onMissing: { missing.insert($0) }, onBatch: preview)
            if !missing.isEmpty {
                var known = Set(entries.map(\.id))
                for path in missing where !known.contains(path.path) {
                    try flag.check()
                    if let entry = try DirectoryReader.entry(at: path, showHidden: hidden),
                       known.insert(entry.id).inserted { entries.append(entry) }
                }
            }
            return entries
        case .folders: return try DirectoryReader.folders(in: url, showHidden: hidden, cancel: flag)
        }
    }) {
        self.limits = limits
        self.reader = reader
        self.didSubscribe = didSubscribe
        subscription = DirectoryChanges.shared.subscribe { [weak self] change in
            guard let self else { return false }
            self.invalidate(change)
            return true
        }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.discardUnused() } }
        pressure.resume()
        self.pressure = pressure
    }

    func watching(_ root: DirectoryEventRoot) -> DirectoryChanges.Subscription {
        let path = root.physical.path
        watchers[path, default: 0] += 1
        aliases[root.display] = root
        aliasUses[root.display, default: 0] += 1
        let registration = DirectoryChanges.shared.register(root)
        return DirectoryChanges.Subscription { [weak self, registration] in
            withExtendedLifetime(registration) {}
            Task { @MainActor in
                guard let self else { return }
                self.watchers[path, default: 1] -= 1
                self.aliasUses[root.display, default: 1] -= 1
                if self.aliasUses[root.display] == 0 {
                    self.aliasUses[root.display] = nil
                    self.aliases[root.display] = nil
                }
                if self.watchers[path] == 0 {
                    self.watchers[path] = nil
                    for key in self.records.keys where key.path == path {
                        self.records[key]?.dirty = true
                        self.records[key]?.pending.roots.insert(URL(fileURLWithPath: path))
                    }
                }
            }
        }
    }

    func invalidate(_ event: DirectoryChange) {
        var change = event
        for root in aliases.values where root.display.path != root.physical.path {
            let related = event.matching(root, recursive: true)
            for (url, effect) in related.paths {
                if let components = root.relativeComponents(of: url.path) {
                    let physical = components.reduce(root.physical) { $0.appendingPathComponent($1, isDirectory: false) }
                    change.paths[physical, default: []].formUnion(effect)
                }
            }
            if !related.roots.isEmpty { change.roots.insert(root.physical) }
        }
        for key in Set(records.keys).union(reads.keys) {
            let components = (key.path as NSString).pathComponents
            let replace = change.roots.contains { components.starts(with: $0.pathComponents) }
                || change.paths.contains { $0.value.contains(.structure) && components.starts(with: $0.key.pathComponents) }
            var relevant = DirectoryChange()
            if replace || change.roots.contains(where: { $0.pathComponents.starts(with: components)
                && $0.pathComponents.count == components.count + 1 }) {
                relevant.roots = [URL(fileURLWithPath: key.path)]
            } else {
                relevant.paths = change.paths.filter { $0.key.deletingLastPathComponent().path == key.path }
            }
            guard !relevant.isEmpty else { continue }
            if replace { remove(key) }
            else {
                records[key]?.dirty = true
                records[key]?.pending.merge(relevant)
            }
            if let read = reads[key] {
                read.change.merge(relevant)
                read.latestPreview = []
                read.attempt = UUID()
            }
        }
    }

    func fetch(_ url: URL, hidden: Bool, scope: Scope = .listing, force: Bool = false,
               onCached: ((DirectorySnapshot) -> Void)? = nil,
               onPreview: (([FileEntry]) -> Void)? = nil) async throws -> DirectorySnapshot {
        let source: Source
        do {
            source = try await Task.detached(priority: .userInitiated) {
                try Source(url, hidden: hidden, scope: scope)
            }.value
        } catch {
            if !Task.isCancelled { invalidate(DirectoryChange(roots: [url])) }
            throw error
        }
        try Task.checkCancellation()
        for key in records.keys where key.path == source.key.path
            && (key.inode != source.key.inode || key.volume != source.key.volume || key.device != source.key.device
                || key.birthNanos != source.key.birthNanos || key.birthSeconds != source.key.birthSeconds) {
            remove(key)
        }
        var localPatch: (DirectorySnapshot, DirectoryChange)?
        if !force, source.local, let (record, folders) = lookup(source.key) {
            let snapshot = folders ? DirectorySnapshot(entries: record.snapshot.entries.filter(\.browsable),
                                                       identity: record.snapshot.identity, version: record.snapshot.version) : record.snapshot
            if !record.dirty, record.snapshot.validated.duration(to: .now) < .seconds(60), watchers[source.key.path] != nil {
                let rendered = try await displayed(snapshot, source: source)
                if let (current, _) = lookup(source.key), current.snapshot.version == record.snapshot.version,
                   !current.dirty, watchers[source.key.path] != nil {
                    DirectoryMetrics.event("Directory Cache Hit", count: snapshot.entries.count)
                    return rendered
                }
                return try await fetch(url, hidden: hidden, scope: scope, onCached: onCached, onPreview: onPreview)
            }
            if watchers[source.key.path] != nil, record.pending.roots.isEmpty,
               !record.pending.paths.isEmpty, record.pending.paths.count <= 200,
               record.snapshot.validated.duration(to: .now) < .seconds(60) {
                localPatch = (snapshot, record.pending)
            }
            if let onCached { onCached(try await displayed(snapshot, source: source)) }
        }
        let observer = UUID()
        let snapshot: DirectorySnapshot = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                let key = source.key
                let read = reads[key] ?? Read()
                let start = reads[key] == nil
                reads[key] = read
                let requestID = read.id
                let preview = onPreview.map { notify in
                    { [weak self] (entries: [FileEntry]) in
                        let display = source.root.display
                        guard display.path != source.root.physical.path else { notify(entries); return }
                        let attempt = self?.reads[key]?.attempt
                        Task { @MainActor [weak self] in
                            let mapped = await Task.detached(priority: .userInitiated) {
                                guard (try? source.verify(display)) != nil else { return nil as [FileEntry]? }
                                return entries.map { $0.displayed(in: display) }
                            }.value
                            guard let mapped, let read = self?.reads[key], read.id == requestID,
                                  read.attempt == attempt, read.latestPreview.count == entries.count,
                                  read.observers[observer] != nil else { return }
                            notify(mapped)
                        }
                    }
                }
                read.observers[observer] = Observer(preview: preview, continuation: continuation)
                didSubscribe(read.observers.count)
                if force, !start {
                    read.change.roots.insert(source.root.physical)
                    read.latestPreview = []
                    read.attempt = UUID()
                } else if read.change.isEmpty, !read.latestPreview.isEmpty {
                    preview?(read.latestPreview)
                }
                if start {
                    if let (snapshot, change) = localPatch, let current = records[key], current.snapshot.version == snapshot.version,
                       current.pending.paths == change.paths, current.pending.roots.isEmpty {
                        reconcile(snapshot, change: change, read: read, source: source)
                    } else { run(read, source: source) }
                } else {
                    DirectoryMetrics.event("Directory Read Joined")
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(source.key, observer: observer) }
        }
        try Task.checkCancellation()
        return try await displayed(snapshot, source: source)
    }

    func discardUnused() {
        for key in records.keys where watchers[key.path] == nil { remove(key) }
    }

    private func displayed(_ snapshot: DirectorySnapshot, source: Source) async throws -> DirectorySnapshot {
        guard source.root.display.path != source.root.physical.path else { return snapshot }
        let display = source.root.display
        let displayed = try await Task.detached(priority: .userInitiated) {
            let entries = snapshot.entries.map { $0.displayed(in: display) }
            try source.verify(display)
            return DirectorySnapshot(entries: entries, identity: snapshot.identity, version: snapshot.version)
        }.value
        try Task.checkCancellation()
        return displayed
    }

    private func lookup(_ key: Key) -> (Record, folders: Bool)? {
        use &+= 1
        if var record = records[key] {
            record.accessed = use
            records[key] = record
            return (record, false)
        }
        guard key.scope == .folders else { return nil }
        let listingKey = Key(path: key.path, volume: key.volume, device: key.device, inode: key.inode,
                             birthSeconds: key.birthSeconds, birthNanos: key.birthNanos, hidden: key.hidden, scope: .listing)
        guard var record = records[listingKey] else { return nil }
        records[listingKey]?.accessed = use
        record.accessed = use
        return (record, true)
    }

    private func cancel(_ key: Key, observer: UUID) {
        guard let read = reads[key] else { return }
        read.observers.removeValue(forKey: observer)?.continuation.resume(throwing: CancellationError())
        if read.observers.isEmpty {
            read.cancel.cancel()
            reads[key] = nil
        }
    }

    private func run(_ read: Read, source: Source) {
        let key = source.key
        let url = source.root.physical
        let cancel = read.cancel
        let reader = reader
        let requestID = read.id
        let attempt = read.attempt
        Task {
            let result = await Task.detached(priority: .userInitiated) { [weak self] in
                Result {
                    try cancel.check()
                    try source.verify(url)
                    let name: StaticString = key.scope == .folders ? "Read Folders" : "Read Listing"
                    let stage = DirectoryMetrics.begin(name)
                    defer { DirectoryMetrics.end(name, stage) }
                    var preview: [FileEntry] = []
                    var next = 128
                    var previous = ContinuousClock.now - .seconds(1)
                    let entries = try reader(url, key.hidden, key.scope, cancel) { batch in
                        preview.append(contentsOf: batch.filter { !DirectoryTemporaryPaths.shared.contains($0.url) })
                        guard preview.count >= next, previous.duration(to: .now) >= .milliseconds(150) else { return }
                        next = preview.count * 2
                        previous = .now
                        let visible = preview
                        DirectoryMetrics.event("Directory Preview", count: visible.count)
                        Task { @MainActor [weak self] in
                            guard let read = self?.reads[key], read.id == requestID, read.attempt == attempt,
                                  read.change.isEmpty, read.latestPreview.count < visible.count else { return }
                            read.latestPreview = visible
                            for observer in read.observers.values { observer.preview?(visible) }
                        }
                    }.filter { !DirectoryTemporaryPaths.shared.contains($0.url) }
                    try cancel.check()
                    try source.verify(url)
                    return DirectorySnapshot(entries: entries, identity: source.identity)
                }
            }.value
            guard let current = reads[key], current.id == requestID else { return }
            if !current.change.isEmpty, case .success = result {
                let change = current.change
                current.change = DirectoryChange()
                current.latestPreview = []
                if change.roots.isEmpty, change.paths.count <= 200, case .success(let snapshot) = result {
                    reconcile(snapshot, change: change, read: current, source: source)
                } else {
                    run(current, source: source)
                }
            } else {
                finish(current, source: source, result: result)
            }
        }
    }

    private func reconcile(_ snapshot: DirectorySnapshot, change: DirectoryChange, read: Read, source: Source) {
        let id = read.id
        let key = source.key
        let cancel = read.cancel
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    let paths = Set(change.paths.keys.map(\.path))
                    var replacements: [String: FileEntry] = [:]
                    for path in paths {
                        try cancel.check()
                        let url = URL(fileURLWithPath: path, isDirectory: false)
                        if let entry = try DirectoryReader.entry(at: url, showHidden: key.hidden),
                           key.scope == .listing || entry.browsable { replacements[entry.id] = entry }
                    }
                    let entries = try DirectoryReader.replacing(snapshot.entries, with: replacements, paths: paths,
                                                                showHidden: key.hidden).entries
                    try source.verify(source.root.physical)
                    return DirectorySnapshot(entries: entries, identity: source.identity)
                }
            }.value
            guard let read = reads[key], read.id == id else { return }
            if !read.change.isEmpty || (try? result.get()) == nil {
                read.change = DirectoryChange()
                run(read, source: source)
            } else {
                finish(read, source: source, result: result)
            }
        }
    }

    private func finish(_ read: Read, source: Source, result: Result<DirectorySnapshot, Error>) {
        reads[source.key] = nil
        switch result {
        case .success(let snapshot):
            if source.local { insert(snapshot, for: source.key) }
        case .failure:
            remove(source.key)
        }
        for observer in read.observers.values { observer.continuation.resume(with: result) }
    }

    private func insert(_ snapshot: DirectorySnapshot, for key: Key) {
        remove(key)
        guard limits.directories > 0, snapshot.entries.count <= limits.entries, snapshot.cost <= limits.bytes else { return }
        use &+= 1
        records[key] = Record(snapshot: snapshot, accessed: use, dirty: watchers[key.path] == nil)
        entryCount += snapshot.entries.count
        bytes += snapshot.cost
        while records.count > limits.directories || entryCount > limits.entries || bytes > limits.bytes {
            guard let oldest = records.min(by: { $0.value.accessed < $1.value.accessed })?.key else { break }
            remove(oldest)
        }
    }

    private func remove(_ key: Key) {
        guard let record = records.removeValue(forKey: key) else { return }
        entryCount -= record.snapshot.entries.count
        bytes -= record.snapshot.cost
    }
}
