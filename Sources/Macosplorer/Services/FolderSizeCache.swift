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
        var listeners: [ObjectIdentifier: (Value) -> Void] = [:]
    }

    private struct Record {
        let value: Value
        let measuredAt = ContinuousClock.now
        var isFresh: Bool { measuredAt.duration(to: .now) < .seconds(60) }
    }

    private let worker = DispatchQueue(label: "com.macosplorer.folder-sizes", qos: .utility)
    private var requests: [String: Request] = [:]
    private var records: [String: Record] = [:]

    var cachedSizes: [String: Int64] {
        records.compactMapValues { record in
            guard record.isFresh, case .measured(let size) = record.value else { return nil }
            return size.bytes
        }
    }

    func value(for url: URL, observer: AnyObject, onResult: @escaping (Value) -> Void) -> Value {
        let path = url.path
        if let record = records[path], record.isFresh { return record.value }

        let observerID = ObjectIdentifier(observer)
        if requests[path] != nil {
            requests[path]?.listeners[observerID] = onResult
            return .calculating
        }

        var request = Request()
        request.listeners[observerID] = onResult
        requests[path] = request
        let (id, cancel) = (request.id, request.cancel)
        worker.async { [weak self] in
            let measured = try? FolderSize.measure(url, cancel: cancel)
            let value = measured.map(Value.measured) ?? .unavailable
            Task { @MainActor in
                guard let self, self.requests[path]?.id == id,
                      let finished = self.requests.removeValue(forKey: path) else { return }
                self.records[path] = Record(value: value)
                if self.records.count > 512,
                   let oldest = self.records.min(by: { $0.value.measuredAt < $1.value.measuredAt }) {
                    self.records.removeValue(forKey: oldest.key)
                }
                for listener in finished.listeners.values { listener(value) }
            }
        }
        return .calculating
    }

    func invalidate(in directory: URL) {
        let path = directory.resolvingSymlinksInPath().path
        let prefix = path.hasSuffix("/") ? path : path + "/"
        let overlaps: (String) -> Bool = { key in
            let resolved = URL(fileURLWithPath: key).resolvingSymlinksInPath().path
            return resolved == path || resolved.hasPrefix(prefix) || path.hasPrefix(resolved + "/")
        }
        for key in records.keys.filter(overlaps) { records.removeValue(forKey: key) }
        for key in requests.keys.filter(overlaps) { requests.removeValue(forKey: key)?.cancel.cancel() }
    }

    func removeAll() {
        requests.values.forEach { $0.cancel.cancel() }
        requests.removeAll()
        records.removeAll()
    }
}
