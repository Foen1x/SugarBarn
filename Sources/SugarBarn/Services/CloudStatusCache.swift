import FileCore
import Foundation

@MainActor
final class CloudStatusCache {
    static let shared = CloudStatusCache()

    enum Lookup {
        case available(CloudFileStatus?)
        case unavailable

        var status: CloudFileStatus? {
            if case .available(let status) = self { return status }
            return nil
        }
    }

    private final class Cached {
        let status: CloudFileStatus?
        let expires: ContinuousClock.Instant

        init(_ status: CloudFileStatus?) {
            self.status = status
            expires = .now + (status == .downloading ? .seconds(2) : .seconds(10))
        }
    }

    private struct Request {
        let id = UUID()
        var observers: [UUID: CheckedContinuation<Lookup, Never>] = [:]
        var started = false
    }

    private let cache = NSCache<NSString, Cached>()
    private var active = 0
    private var generations: [String: Int] = [:]
    private var nextGeneration = 0
    private var baseGeneration = 0
    private let read: @Sendable (URL) throws -> CloudFileStatus?

    init(read: @escaping @Sendable (URL) throws -> CloudFileStatus? = { try CloudFileStatus.metadata(at: $0) }) {
        self.read = read
        cache.countLimit = 10_000
        cache.totalCostLimit = 16 * 1024 * 1024
    }

    func status(for entry: FileEntry, revision: Int = 0) async -> CloudFileStatus? {
        await lookup(for: entry, revision: revision).status
    }

    func lookup(for entry: FileEntry, revision: Int = 0) async -> Lookup {
        let requestKey = Key(entry: entry, revision: revision, generation: generation(for: entry.id))
        if let cached = cache.object(forKey: requestKey.cacheKey), cached.expires > .now { return .available(cached.status) }
        let observer = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .unavailable); return }
                if tracked[requestKey] == nil {
                    if CloudLocations.contains(entry.url) { pendingCloud.append(requestKey) }
                    else { pendingLocal.append(requestKey) }
                }
                tracked[requestKey, default: Request()].observers[observer] = continuation
                start()
            }
        } onCancel: {
            Task { @MainActor in self.cancel(requestKey, observer: observer) }
        }
    }

    func generation(for path: String) -> Int { generations[path, default: baseGeneration] }

    func invalidate(_ paths: Set<String>) {
        nextGeneration += 1
        if generations.count + paths.count > 10_000 {
            generations = [:]
            baseGeneration = nextGeneration
            cache.removeAllObjects()
        }
        for path in paths { generations[path] = nextGeneration }
    }

    private struct Key: Hashable {
        let entry: FileEntry
        let revision: Int
        let generation: Int

        var cacheKey: NSString {
            "\(entry.id)|\(entry.size)|\(entry.modified?.timeIntervalSinceReferenceDate ?? 0)|\(revision)|\(generation)" as NSString
        }
    }

    private var tracked: [Key: Request] = [:]
    // Classify each new request once. Rechecking all pending paths for every
    // completion was quadratic on large grids, entirely on the main actor.
    private var pendingCloud: [Key] = []
    private var pendingLocal: [Key] = []

    private func cancel(_ key: Key, observer: UUID) {
        tracked[key]?.observers.removeValue(forKey: observer)?.resume(returning: .unavailable)
        if let request = tracked[key], !request.started, request.observers.isEmpty {
            tracked[key] = nil
            pendingCloud.removeAll { $0 == key }
            pendingLocal.removeAll { $0 == key }
        }
    }

    private func start() {
        while active < 4, !pendingCloud.isEmpty || !pendingLocal.isEmpty {
            let key = pendingCloud.isEmpty ? pendingLocal.removeFirst() : pendingCloud.removeFirst()
            guard let request = tracked[key] else { continue }
            tracked[key]?.started = true
            active += 1
            let read = read
            Task { [self] in
                let result = await Task.detached(priority: .utility) { Result { try read(key.entry.url) } }.value
                active -= 1
                if tracked[key]?.id == request.id, let completed = tracked.removeValue(forKey: key) {
                    let lookup: Lookup
                    if case .success(let status) = result, generation(for: key.entry.id) == key.generation {
                        cache.setObject(Cached(status), forKey: key.cacheKey, cost: 128 + key.entry.id.utf8.count)
                        lookup = .available(status)
                    } else { lookup = .unavailable }
                    for observer in completed.observers.values { observer.resume(returning: lookup) }
                }
                start()
            }
        }
    }
}
