import FileCore
import Foundation

@MainActor
final class FolderSizeCache {
    enum Value {
        case calculating, measured(FolderSize), unavailable
    }

    static let shared = FolderSizeCache()

    private struct Request {
        let id = UUID()
        let cancel = CancellationFlag()
    }

    private struct Record {
        let value: Value
        let measuredAt = ContinuousClock.now
        var isFresh: Bool { measuredAt.duration(to: .now) < .seconds(60) }
    }

    private let worker = DispatchQueue(label: "com.sugarbarn.folder-sizes", qos: .utility)
    private var requests: [String: Request] = [:]
    private var records: [String: Record] = [:]
    private var observed: [String: [ObjectIdentifier: (Value) -> Void]] = [:]
    private var physical: [String: [String]] = [:]

    var cachedSizes: [String: Int64] {
        records.compactMapValues { record in
            guard record.isFresh, case .measured(let size) = record.value else { return nil }
            return size.bytes
        }
    }

    func value(for url: URL, observer: AnyObject, onResult: @escaping (Value) -> Void) -> Value {
        let path = url.path
        observed[path, default: [:]][ObjectIdentifier(observer)] = onResult
        if let record = records[path], record.isFresh { return record.value }
        if requests[path] != nil { return .calculating }
        start(url)
        return .calculating
    }

    private func start(_ url: URL) {
        let path = url.path
        let request = Request()
        requests[path] = request
        let id = request.id
        worker.async { [weak self] in
            let components = DirectoryEventRoot(url)?.physical.pathComponents
            Task { @MainActor in
                guard let self, self.requests[path]?.id == id else { return }
                self.physical[path] = components
                self.measure(url, request: request)
            }
        }
    }

    private func measure(_ url: URL, request: Request) {
        let path = url.path
        let (id, cancel) = (request.id, request.cancel)
        worker.async { [weak self] in
            guard !cancel.isCancelled else { return }
            let stage = DirectoryMetrics.begin("Folder Size")
            let measured = try? FolderSize.measure(url, cancel: cancel)
            DirectoryMetrics.end("Folder Size", stage)
            let value = measured.map(Value.measured) ?? .unavailable
            Task { @MainActor in
                guard let self, self.requests[path]?.id == id,
                      self.requests.removeValue(forKey: path) != nil else { return }
                self.records[path] = Record(value: value)
                if self.records.count > 512,
                   let oldest = self.records.min(by: { $0.value.measuredAt < $1.value.measuredAt }) {
                    self.records.removeValue(forKey: oldest.key)
                    self.physical.removeValue(forKey: oldest.key)
                }
                for listener in (self.observed[path] ?? [:]).values { listener(value) }
            }
        }
    }

    func invalidate(paths: Set<URL>, roots: Set<URL>) {
        let changes = paths.map(\.pathComponents)
        let scopes = roots.map(\.pathComponents)
        let keys = Set(records.keys).union(requests.keys)
        for key in keys {
            let display = (key as NSString).pathComponents
            let candidates = [display, physical[key]].compactMap { $0 }
            let matches = candidates.contains { candidate in
                changes.contains { $0.starts(with: candidate) }
                    || scopes.contains { $0.starts(with: candidate) || candidate.starts(with: $0) }
            }
            guard matches else { continue }
            records[key] = nil
            physical[key] = nil
            requests.removeValue(forKey: key)?.cancel.cancel()
            if let listeners = observed[key], !listeners.isEmpty {
                for listener in listeners.values { listener(.calculating) }
                start(URL(fileURLWithPath: key, isDirectory: true))
            }
        }
    }

    func removeObserver(_ observer: AnyObject, keeping isVisible: (String) -> Bool = { _ in false }) {
        let id = ObjectIdentifier(observer)
        for key in observed.keys where !isVisible(key) {
            observed[key]?[id] = nil
            if observed[key]?.isEmpty == true {
                observed[key] = nil
                requests.removeValue(forKey: key)?.cancel.cancel()
                if records[key] == nil { physical[key] = nil }
            }
        }
    }

    func removeAll() {
        requests.values.forEach { $0.cancel.cancel() }
        requests.removeAll()
        records.removeAll()
        physical.removeAll()
        observed.removeAll()
    }
}
