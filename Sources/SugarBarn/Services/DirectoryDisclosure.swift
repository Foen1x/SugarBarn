import FileCore
import Foundation
import Observation

@MainActor
@Observable
final class DirectoryDisclosure {
    struct Request: Equatable, Sendable {
        let url: URL
        let showHidden: Bool
        var foldersOnly = false
        var watchRoot = false
    }

    private static let visible = NSHashTable<DirectoryDisclosure>.weakObjects()
    private static let subscription = DirectoryChanges.shared.subscribe { change in
        invalidate(change)
        return true
    }
    private static let worker: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.sugarbarn.directory-disclosure"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    private struct CacheKey: Hashable {
        let path: String
        let showHidden: Bool
        let foldersOnly: Bool
    }

    private struct CacheEntry {
        let value: Bool
        let identity: FileIdentity
        let validated: ContinuousClock.Instant
    }

    private static var cache: [CacheKey: CacheEntry] = [:]

    private(set) var canExpand = false

    private func publish(_ value: Bool) {
        guard canExpand != value else { return }
        canExpand = value
        didChange?(value)
    }

    @ObservationIgnored var didChange: ((Bool) -> Void)?
    @ObservationIgnored private var request: Request?
    @ObservationIgnored private var root: DirectoryEventRoot?
    @ObservationIgnored private var watcher: DirectoryEvents?
    @ObservationIgnored private var read: Task<Void, Never>?

    deinit { read?.cancel() }

    func observe(_ next: Request?) {
        guard next != request else { return }
        if request?.url != next?.url || request?.watchRoot != next?.watchRoot {
            watcher = nil
            root = nil
        }
        request = next
        publish(false)
        if next != nil {
            _ = Self.subscription
            Self.visible.add(self)
        } else {
            Self.visible.remove(self)
        }
        refresh()
    }

    static func invalidate(_ change: DirectoryChange) {
        var affected: Set<String> = []
        for (url, effect) in change.paths where !effect.isDisjoint(with: [.structure, .attributes]) {
            affected.insert(url.deletingLastPathComponent().path)
            if effect.contains(.structure) { affected.insert(url.path) }
        }
        guard !affected.isEmpty || !change.roots.isEmpty else { return }
        invalidateCache(change)
        guard visible.count > 0 else { return }
        for disclosure in visible.allObjects {
            guard let request = disclosure.request else { continue }
            let urls = [disclosure.root?.physical, request.url].compactMap { $0 }
            if urls.contains(where: { url in
                affected.contains(url.path) || change.roots.contains { url.pathComponents.starts(with: $0.pathComponents) }
            }) {
                disclosure.refresh()
            }
        }
    }

    private func refresh() {
        read?.cancel()
        read = nil
        guard let request else { return }
        if let root = DirectoryEventRoot(request.url),
           let value = Self.cachedValue(root: root, request: request) {
            self.root = root
            publish(value)
            installWatcher(root, request: request)
            DirectoryMetrics.event("Directory Disclosure Cache Hit")
            return
        }
        read = Task { [weak self] in
            let cancel = CancellationFlag()
            let result: (DirectoryEventRoot?, FileIdentity?, Bool) = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    Self.worker.addOperation {
                        guard !cancel.isCancelled else { continuation.resume(returning: (nil, nil, false)); return }
                        let root = DirectoryEventRoot(request.url)
                        let identity = root.flatMap { try? FileIdentity($0.physical, follow: true) }
                        let value = Self.hasVisibleChild(root?.physical ?? request.url, request: request, cancel: cancel)
                        continuation.resume(returning: (root, identity, value))
                    }
                }
            } onCancel: {
                cancel.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            self.read = nil
            if self.root?.physical != result.0?.physical { self.watcher = nil }
            self.root = result.0
            self.publish(result.2)
            if let root = result.0, let identity = result.1 {
                Self.cache[CacheKey(path: root.physical.path, showHidden: request.showHidden,
                                    foldersOnly: request.foldersOnly)] =
                    CacheEntry(value: result.2, identity: identity, validated: .now)
                if Self.cache.count > 512 { Self.cache.removeValue(forKey: Self.cache.keys.first!) }
            }
            DirectoryMetrics.event("Directory Disclosure Read")
            if let root = result.0 { self.installWatcher(root, request: request, refreshAfterInstall: true) }
        }
    }

    private func installWatcher(_ root: DirectoryEventRoot, request: Request, refreshAfterInstall: Bool = false) {
        guard request.watchRoot, watcher == nil else { return }
        watcher = DirectoryEvents(root: root) { [weak self] events in
            let change = DirectoryChange(events: events.filter { !$0.isFile || $0.needsRescan }, root: root)
                .matching(root, recursive: false)
            Task { @MainActor in
                guard let self, self.root?.physical == root.physical else { return }
                if events.contains(where: \.rootChanged) { self.watcher = nil }
                if !change.isEmpty {
                    Self.invalidateCache(change)
                    self.refresh()
                }
            }
        }
        if refreshAfterInstall, watcher != nil { refresh() }
    }

    private static func cachedValue(root: DirectoryEventRoot, request: Request) -> Bool? {
        let key = CacheKey(path: root.physical.path, showHidden: request.showHidden, foldersOnly: request.foldersOnly)
        guard let cached = cache[key], cached.validated.duration(to: .now) < DirectoryListingStore.retention,
              (try? DirectoryEventRoot.verify(root.physical, matches: cached.identity)) == cached.identity else {
            cache[key] = nil
            return nil
        }
        return cached.value
    }

    private static func invalidateCache(_ change: DirectoryChange) {
        guard !cache.isEmpty else { return }
        let changedPaths = change.paths.keys.map { $0.resolvingSymlinksInPath() }
        let changedRoots = change.roots.map { $0.resolvingSymlinksInPath() }
        cache = cache.filter { key, _ in
            let path = URL(fileURLWithPath: key.path).resolvingSymlinksInPath()
            let affectedByRoot = changedRoots.contains {
                path.pathComponents.starts(with: $0.pathComponents) || $0.pathComponents.starts(with: path.pathComponents)
            }
            let affectedByPath = changedPaths.contains { changed in
                changed.path == path.path || changed.deletingLastPathComponent().path == path.path
                    || changed.pathComponents.starts(with: path.pathComponents)
            }
            return !affectedByRoot && !affectedByPath
        }
    }

    private nonisolated static func hasVisibleChild(_ url: URL, request: Request, cancel: CancellationFlag) -> Bool {
        var options: FileManager.DirectoryEnumerationOptions = [.skipsSubdirectoryDescendants]
        if !request.showHidden { options.insert(.skipsHiddenFiles) }
        let keys: [URLResourceKey] = request.foldersOnly ? [.isDirectoryKey, .isPackageKey] : []
        var failed = false
        guard let entries = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: options,
                                                            errorHandler: { _, _ in failed = true; return false }) else { return true }
        for case let child as URL in entries {
            if cancel.isCancelled { return false }
            if !request.foldersOnly { return true }
            guard let values = try? child.resourceValues(forKeys: Set(keys)) else { return true }
            if values.isDirectory == true, values.isPackage != true { return true }
        }
        return failed
    }
}
