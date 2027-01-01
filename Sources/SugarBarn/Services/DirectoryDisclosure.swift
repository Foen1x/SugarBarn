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
    private static let worker: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.sugarbarn.directory-disclosure"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    private(set) var canExpand = false {
        didSet { if oldValue != canExpand { didChange?(canExpand) } }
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
        canExpand = false
        if next != nil { Self.visible.add(self) }
        else { Self.visible.remove(self) }
        refresh()
    }

    static func invalidate(_ change: DirectoryChange) {
        let affected = Set(change.paths.lazy.filter { !$0.value.intersection([.structure, .attributes]).isEmpty }
            .map { $0.key.deletingLastPathComponent().path })
        guard !affected.isEmpty || !change.roots.isEmpty else { return }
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
        read = Task { [weak self] in
            let cancel = CancellationFlag()
            let result: (DirectoryEventRoot?, Bool) = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    Self.worker.addOperation {
                        guard !cancel.isCancelled else { continuation.resume(returning: (nil, false)); return }
                        let root = DirectoryEventRoot(request.url)
                        continuation.resume(returning: (root, Self.hasVisibleChild(root?.physical ?? request.url,
                                                                                   request: request, cancel: cancel)))
                    }
                }
            } onCancel: {
                cancel.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            self.read = nil
            self.root = result.0
            self.canExpand = result.1
            if request.watchRoot, self.watcher == nil, let root = result.0 {
                self.watcher = DirectoryEvents(root: root) { events in
                    let change = DirectoryChange(events: events.filter { !$0.isFile || $0.needsRescan }, root: root)
                    Task { @MainActor in Self.invalidate(change) }
                }
                if self.watcher != nil { self.refresh() }
            }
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
            guard let values = try? child.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isDirectory == true, values.isPackage != true { return true }
        }
        return failed
    }
}
