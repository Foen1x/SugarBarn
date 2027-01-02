import FileCore
import Foundation

extension DirectoryReader {
    /// Apply verified child entries while preserving the order of untouched rows.
    static func replacing(_ entries: [FileEntry], with replacements: [String: FileEntry],
                          paths: Set<String>, showHidden: Bool) throws -> (entries: [FileEntry], renamed: [String: String]) {
        let added = Set(replacements.keys).subtracting(entries.lazy.map(\.id))
        let addedNames = Set(added.map { $0.folding(options: .caseInsensitive, locale: nil) })
        var pending = replacements
        var renamed: [String: String] = [:]
        var result = try entries.compactMap { entry -> FileEntry? in
            if let updated = pending.removeValue(forKey: entry.id) { return updated }
            // A case-only rename may deliver only one side of the change. On a
            // case-sensitive volume an independently existing spelling is kept.
            if !addedNames.isEmpty, addedNames.contains(entry.id.folding(options: .caseInsensitive, locale: nil)),
               let actual = try Self.entry(at: entry.url, showHidden: showHidden),
               actual.id != entry.id, replacements[actual.id] != nil {
                renamed[entry.id] = actual.id
                return nil
            }
            return paths.contains(entry.id) ? nil : entry
        }
        result.append(contentsOf: pending.values)
        return (result, renamed)
    }
}

struct DirectoryChange: Sendable {
    struct Effect: OptionSet, Sendable {
        let rawValue: UInt8
        static let content = Self(rawValue: 1 << 0)
        static let attributes = Self(rawValue: 1 << 1)
        static let structure = Self(rawValue: 1 << 2)
    }

    var paths: [URL: Effect] = [:]
    var roots: Set<URL> = []
    var renames: [URL: URL] = [:]
    var flush: Set<URL> = []
    var remoteParentsByConnection: [UUID: Set<RemotePath>] = [:]
    var applications: Set<String> = []
    var manual = false
    var immediate = false

    init(paths: [URL] = [], effect: Effect = [.content, .structure], roots: Set<URL> = [],
         renames: [URL: URL] = [:], immediate: Bool = false) {
        for path in paths {
            self.paths[URL(fileURLWithPath: path.path, isDirectory: false)] = effect
        }
        self.roots = roots
        self.renames = renames
        self.immediate = immediate
    }

    init(events: [DirectoryEvent], root: DirectoryEventRoot) {
        for event in events {
            guard !event.needsRescan, let path = root.displayedPath(event.path), path.path != root.display.path else {
                roots.insert(root.display)
                continue
            }
            guard !DirectoryTemporaryPaths.shared.contains(path) && !DirectoryTemporaryPaths.shared.contains(URL(fileURLWithPath: event.path)) else { continue }
            var effect: Effect = []
            if event.changesContent { effect.insert(.content) }
            if event.changesAttributes { effect.insert(.attributes) }
            if event.changesStructure { effect.insert(.structure) }
            if !effect.isEmpty { paths[path, default: []].formUnion(effect) }
        }
    }

    init(batchRename: BatchRenameResult) {
        self.init(immediate: true)
        let records = batchRename.undoRecords
        let destinations = batchRename.resultingURLs(for: records.map(\.original))
        for (record, destination) in zip(records, destinations) {
            recordRename(from: record.original, to: destination, identity: record.identity)
        }
    }

    var renamedFolders: [URL: URL] { renames.filter { $0.key.hasDirectoryPath } }

    var isEmpty: Bool { !manual && paths.isEmpty && roots.isEmpty && flush.isEmpty && remoteParentsByConnection.isEmpty && applications.isEmpty }

    mutating func recordRename(from old: URL, to new: URL, identity: FileIdentity) {
        // The destination may already have moved again by the time observers receive this change.
        let source = URL(fileURLWithPath: old.path, isDirectory: identity.directory)
        let target = URL(fileURLWithPath: new.path, isDirectory: identity.directory)
        renames[source] = target
        for url in [old, new] {
            paths[URL(fileURLWithPath: url.path, isDirectory: false), default: []].formUnion([.content, .structure])
        }
    }

    mutating func merge(_ other: Self) {
        for (url, effect) in other.paths { paths[url, default: []].formUnion(effect) }
        roots.formUnion(other.roots)
        flush.formUnion(other.flush)
        applications.formUnion(other.applications)
        for (connection, paths) in other.remoteParentsByConnection { remoteParentsByConnection[connection, default: []].formUnion(paths) }
        let destinations = Dictionary(other.renames.map { ($0.key.path, $0.value) }, uniquingKeysWith: { _, latest in latest })
        for (origin, destination) in renames {
            if let latest = destinations[destination.path] { renames[origin] = latest }
        }
        renames.merge(other.renames) { existing, _ in existing }
        manual = manual || other.manual
        immediate = immediate || other.immediate
    }

    func matching(_ root: DirectoryEventRoot, recursive: Bool) -> Self {
        var result = Self()
        result.manual = manual
        result.immediate = immediate
        for url in flush where root.relativeComponents(of: url.path)?.isEmpty == true { result.flush.insert(root.display) }
        if !result.flush.isEmpty { result.immediate = true }
        for scope in roots {
            if root.isWithin(scope) || root.relativeComponents(of: scope.path).map({ recursive || $0.count <= 1 }) == true {
                result.roots.insert(root.display)
            }
        }
        for (path, effect) in paths {
            if let components = root.relativeComponents(of: path.path) {
                if components.isEmpty { result.roots.insert(root.display) }
                else if recursive || components.count == 1 {
                    let displayed = components.reduce(root.display) { $0.appendingPathComponent($1, isDirectory: false) }
                    result.paths[displayed, default: []].formUnion(effect)
                }
            } else if effect.contains(.structure), root.isWithin(path) {
                result.roots.insert(root.display)
            }
        }
        for (old, new) in renames {
            if let source = root.displayedPath(old.path), let target = root.displayedPath(new.path) {
                result.renames[source] = target
            }
        }
        return result
    }
}

extension DirectoryEventRoot {
    func isWithin(_ root: URL) -> Bool {
        let prefix = root.standardizedFileURL.pathComponents
        return display.pathComponents.starts(with: prefix) || physical.pathComponents.starts(with: prefix)
    }
}

@MainActor
final class DirectoryChanges {
    static let shared = DirectoryChanges()
    private var observers: [UUID: (DirectoryChange) -> Bool] = [:]
    private var roots: [UUID: DirectoryEventRoot] = [:]

    final class Subscription {
        private let unsubscribe: @Sendable () -> Void
        init(_ unsubscribe: @escaping @Sendable () -> Void) { self.unsubscribe = unsubscribe }
        deinit { unsubscribe() }
    }

    func subscribe(_ receive: @escaping (DirectoryChange) -> Bool) -> Subscription {
        let id = UUID()
        observers[id] = receive
        return Subscription { [weak self] in Task { @MainActor in self?.observers[id] = nil } }
    }

    func register(_ root: DirectoryEventRoot) -> Subscription {
        let id = UUID()
        roots[id] = root
        return Subscription { [weak self] in Task { @MainActor in self?.roots[id] = nil } }
    }

    func submit(_ change: DirectoryChange) {
        guard !change.isEmpty else { return }
        let aliases = roots.values.filter { $0.display.path != $0.physical.path }
            .sorted { $0.display.pathComponents.count > $1.display.pathComponents.count }
        func physical(_ url: URL) -> URL {
            let parts = url.pathComponents
            for root in aliases where parts.starts(with: root.display.pathComponents) {
                return parts.dropFirst(root.display.pathComponents.count).reduce(root.physical) {
                    $0.appendingPathComponent($1, isDirectory: url.hasDirectoryPath)
                }
            }
            return url
        }
        var routed = change
        for (path, effect) in change.paths { routed.paths[physical(path), default: []].formUnion(effect) }
        routed.roots.formUnion(change.roots.map(physical))
        routed.flush.formUnion(change.flush.map(physical))
        for (old, new) in change.renames { routed.renames[physical(old)] = physical(new) }
        for (id, receive) in observers where !receive(routed) { observers[id] = nil }
    }
}

@MainActor
final class DirectoryRefreshSchedule {
    private let clock: () -> ContinuousClock.Instant
    private let wait: (ContinuousClock.Instant) async throws -> Void
    private let ready: () -> Bool
    private let perform: (DirectoryChange) -> Void
    private var pending = DirectoryChange()
    private var lastStart: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?

    init(clock: @escaping () -> ContinuousClock.Instant = { .now },
         wait: @escaping (ContinuousClock.Instant) async throws -> Void = { try await ContinuousClock().sleep(until: $0) },
         ready: @escaping () -> Bool = { true },
         perform: @escaping (DirectoryChange) -> Void) {
        self.clock = clock
        self.wait = wait
        self.ready = ready
        self.perform = perform
    }

    var hasPending: Bool { !pending.isEmpty }

    func submit(_ change: DirectoryChange) {
        guard hasPending || change.manual || !change.paths.isEmpty || !change.roots.isEmpty else { return }
        pending.merge(change)
        drain()
    }

    func drain() {
        guard hasPending, ready() else { return }
        let now = clock()
        if !pending.manual, !pending.immediate, let deadline = lastStart.map({ $0 + .milliseconds(200) }), deadline > now {
            if timer == nil {
                timer = Task { [weak self, wait] in
                    do { try await wait(deadline) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    self.timer = nil
                    self.drain()
                }
            }
            return
        }
        timer?.cancel()
        timer = nil
        lastStart = now
        DirectoryMetrics.event("Directory Changes", count: pending.paths.count)
        let change = pending
        pending = DirectoryChange()
        perform(change)
    }

    func cancel() {
        timer?.cancel()
        timer = nil
        pending = DirectoryChange()
        lastStart = nil
    }

    deinit { timer?.cancel() }
}

final class DirectoryTemporaryPaths: @unchecked Sendable {
    static let shared = DirectoryTemporaryPaths()
    private let lock = NSLock()
    private var paths: [URL: Set<String>] = [:]
    private var active: Set<String> = []

    func set(_ url: URL, active enabled: Bool) {
        if enabled {
            let parent = DirectoryEventRoot(url.deletingLastPathComponent())?.physical
            let equivalents = Set([url.path, parent?.appendingPathComponent(url.lastPathComponent).path].compactMap { $0 })
            lock.withLock {
                paths[url] = equivalents
                active.formUnion(equivalents)
            }
        } else {
            lock.withLock {
                if let equivalents = paths.removeValue(forKey: url) { active.subtract(equivalents) }
            }
        }
    }

    func contains(_ url: URL) -> Bool { lock.withLock { active.contains(url.path) } }
}
