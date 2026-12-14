import FileCore
import Foundation
import Observation

@MainActor
@Observable
final class DirectoryOutline {
    struct Listing: Sendable {
        let entries: [FileEntry]
        let version = UUID()
    }

    typealias Reader = @Sendable (URL, Bool, CancellationFlag) throws -> [FileEntry]

    private final class Branch {
        let url: URL
        var listing: Listing?
        var read: Task<Void, Never>?
        var watcher: DirectoryEvents?
        var error: String?
        var valid = false

        init(_ url: URL) { self.url = url }
        deinit { read?.cancel() }
    }

    @ObservationIgnored private var branches: [String: Branch] = [:]
    @ObservationIgnored private var expanded: Set<String> = []
    @ObservationIgnored private var closed: [String] = []
    @ObservationIgnored private var showHidden = false
    @ObservationIgnored private var reader: Reader
    @ObservationIgnored var didChange: ((String?) -> Void)?
    private(set) var revision = 0

    init(reader: @escaping Reader = { url, hidden, cancel in
        try DirectoryReader.entries(in: url, showHidden: hidden, cancel: cancel, includeDetailMetadata: false)
    }) {
        self.reader = reader
    }

    var listings: [String: Listing] {
        Dictionary(uniqueKeysWithValues: expanded.map { path in
            (path, branches[path]?.listing ?? Listing(entries: []))
        })
    }
    var cachedVersions: Set<UUID> {
        Set(branches.values.compactMap { $0.listing?.version })
    }

    func isExpanded(_ path: String) -> Bool { expanded.contains(path) }
    func children(of path: String) -> [FileEntry] { branches[path]?.listing?.entries ?? [] }
    func isLoading(_ path: String) -> Bool { branches[path]?.listing == nil && branches[path]?.read != nil }
    func error(for path: String) -> String? { branches[path]?.error }

    func setExpanded(_ url: URL, expanded isOpen: Bool, showHidden: Bool, reportError: Bool = false) {
        if self.showHidden != showHidden { refresh(showHidden: showHidden) }
        let path = url.path
        if isOpen {
            guard expanded.insert(path).inserted else { return }
            closed.removeAll { $0 == path }
            let branch = branches[path] ?? Branch(url)
            branches[path] = branch
            if branch.watcher == nil { watch(branch) }
            if !branch.valid {
                branch.listing = nil
                load(branch, reportError: reportError)
            }
        } else {
            guard expanded.contains(path) else { return }
            let prefix = path.hasSuffix("/") ? path : path + "/"
            for key in expanded.filter({ $0 == path || $0.hasPrefix(prefix) }) {
                expanded.remove(key)
                guard let branch = branches[key] else { continue }
                cancelRead(branch)
                if branch.valid && branch.watcher != nil {
                    closed.append(key)
                } else {
                    branches.removeValue(forKey: key)
                }
            }
            trimCache()
        }
        changed(path)
    }

    func reset() {
        suspend()
        branches.removeAll()
        expanded.removeAll()
        revision += 1
    }

    func suspend() {
        clearClosed()
        for branch in branches.values {
            cancelRead(branch)
            branch.watcher = nil
            branch.valid = false
        }
    }

    func refresh(showHidden: Bool, reader: Reader? = nil) {
        let optionsChanged = self.showHidden != showHidden || reader != nil
        self.showHidden = showHidden
        if let reader { self.reader = reader }
        clearClosed()
        for path in expanded {
            guard let branch = branches[path] else { continue }
            if optionsChanged { branch.listing = nil }
            branch.valid = false
            if branch.watcher == nil { watch(branch) }
            load(branch)
        }
        revision += 1
        if optionsChanged && !expanded.isEmpty { didChange?(nil) }
    }

    private func clearClosed() {
        for path in closed { branches.removeValue(forKey: path) }
        closed.removeAll()
    }

    private func trimCache() {
        var count = closed.reduce(0) { $0 + (branches[$1]?.listing?.entries.count ?? 0) }
        while closed.count > 24 || count > 20_000 {
            let path = closed.removeFirst()
            count -= branches.removeValue(forKey: path)?.listing?.entries.count ?? 0
        }
    }

    private func cancelRead(_ branch: Branch) {
        branch.read?.cancel()
        branch.read = nil
    }

    private func changed(_ path: String) {
        revision += 1
        didChange?(path)
    }

    private func watch(_ branch: Branch) {
        let path = branch.url.resolvingSymlinksInPath().path
        let depth = (path as NSString).pathComponents.count
        branch.watcher = DirectoryEvents(path: path, events: { [weak self, weak branch] paths in
            guard paths?.contains(where: { ($0 as NSString).pathComponents.count <= depth + 1 }) ?? true else { return }
            Task { @MainActor in
                guard let self, let branch, branch.watcher != nil, self.branches[branch.url.path] === branch else { return }
                branch.valid = false
                if self.expanded.contains(branch.url.path) {
                    self.load(branch)
                } else {
                    self.closed.removeAll { $0 == branch.url.path }
                    self.branches.removeValue(forKey: branch.url.path)
                }
            }
        })
    }

    private func load(_ branch: Branch, reportError: Bool = false) {
        cancelRead(branch)
        branch.error = nil
        let url = branch.url
        let hidden = showHidden
        let reader = reader
        branch.read = Task { [weak self, weak branch] in
            let cancel = CancellationFlag()
            let result = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) {
                    Result { try reader(url, hidden, cancel) }
                }.value
            } onCancel: {
                cancel.cancel()
            }
            guard !Task.isCancelled, let self, let branch, self.branches[url.path] === branch else { return }
            branch.read = nil
            switch result {
            case .success(let entries):
                branch.listing = Listing(entries: entries)
                branch.valid = true
            case .failure(let error):
                branch.listing = nil
                branch.error = error.localizedDescription
                if reportError { showError("无法展开目录", error.localizedDescription) }
            }
            self.changed(url.path)
        }
    }
}
