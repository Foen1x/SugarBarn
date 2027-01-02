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
        let pendingListing = Listing(entries: [])
        var read: Task<Void, Never>?
        var loadingFeedback: Task<Void, Never>?
        var watcher: DirectoryChanges.Subscription?
        var watchSetup: Task<Void, Never>?
        var unsorted: [FileEntry]?
        var dates: [DirectoryTreeOrder.Criterion: [String: Date]] = [:]
        var sortedBy: DirectoryTreeOrder?
        var root: DirectoryEventRoot?
        var schedule: DirectoryRefreshSchedule?
        var error: String?
        var valid = false
        var cachedCount: Int { max(listing?.entries.count ?? 0, unsorted?.count ?? 0) }

        init(_ url: URL) { self.url = url }
        deinit { read?.cancel(); loadingFeedback?.cancel(); watchSetup?.cancel() }
    }

    @ObservationIgnored private var branches: [String: Branch] = [:]
    @ObservationIgnored private(set) var expanded: Set<String> = []
    @ObservationIgnored private var closed: [String] = []
    @ObservationIgnored private var showHidden = false
    @ObservationIgnored private var reader: Reader?
    @ObservationIgnored private var order = DirectoryTreeOrder()
    @ObservationIgnored private let foldersOnly: Bool
    @ObservationIgnored private var subscription: DirectoryChanges.Subscription?
    @ObservationIgnored private var pressure: DispatchSourceMemoryPressure?
    @ObservationIgnored var foldersSortByDate = false
    @ObservationIgnored var didChange: ((String?) -> Void)?
    private(set) var revision = 0
    private(set) var changedPath: String?

    init(foldersOnly: Bool = false, reader: Reader? = nil) {
        self.reader = reader
        self.foldersOnly = foldersOnly
        subscription = DirectoryChanges.shared.subscribe { [weak self] change in
            guard let self else { return false }
            self.invalidate(change)
            return true
        }
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.clearClosed() }
        }
        pressure.resume()
        self.pressure = pressure
    }

    var listings: [String: Listing] {
        Dictionary(uniqueKeysWithValues: expanded.map { path in
            (path, branches[path]?.listing ?? branches[path]?.pendingListing ?? Listing(entries: []))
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
                // Start the read before laying out a spinner. Fast local reads can
                // publish the arrow and children in a single view update.
                branch.loadingFeedback = Task { [weak self, weak branch] in
                    do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    guard let self, let branch, self.branches[path] === branch,
                          self.expanded.contains(path), self.isLoading(path) else { return }
                    self.changed(path)
                }
                return
            } else if foldersOnly, reader == nil, branch.sortedBy != order || branch.listing == nil {
                sortBranch(branch)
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
        changedPath = nil
        revision += 1
    }

    func suspend() {
        clearClosed()
        for branch in branches.values {
            cancelRead(branch)
            branch.watcher = nil
            branch.watchSetup?.cancel()
            branch.watchSetup = nil
            branch.schedule?.cancel()
            branch.schedule = nil
            branch.root = nil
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
            if optionsChanged {
                branch.listing = nil
                branch.unsorted = nil
            }
            branch.dates = [:]
            branch.valid = false
            if branch.watcher == nil { watch(branch) }
            load(branch, force: true)
        }
        changedPath = nil
        revision += 1
        if optionsChanged && !expanded.isEmpty { didChange?(nil) }
    }

    func setOrder(_ order: DirectoryTreeOrder) {
        guard self.order != order else { return }
        self.order = order
        foldersSortByDate = order.criterion != .name
        for path in expanded {
            guard let branch = branches[path] else { continue }
            if branch.unsorted != nil, branch.valid { sortBranch(branch) }
        }
    }

    private func clearClosed() {
        for path in closed { branches.removeValue(forKey: path) }
        closed.removeAll()
    }

    private func trimCache() {
        var count = closed.reduce(0) { $0 + (branches[$1]?.cachedCount ?? 0) }
        while closed.count > 24 || count > 20_000 {
            let path = closed.removeFirst()
            count -= branches.removeValue(forKey: path)?.cachedCount ?? 0
        }
    }

    private func cancelRead(_ branch: Branch) {
        branch.loadingFeedback?.cancel()
        branch.loadingFeedback = nil
        branch.read?.cancel()
        branch.read = nil
    }

    private func changed(_ path: String) {
        branches[path]?.loadingFeedback?.cancel()
        branches[path]?.loadingFeedback = nil
        changedPath = path
        revision += 1
        didChange?(path)
    }

    func invalidate(_ change: DirectoryChange) {
        for branch in Array(branches.values) {
            guard let root = branch.root else { continue }
            let matched = change.matching(root, recursive: foldersOnly && foldersSortByDate)
            guard !matched.paths.isEmpty || !matched.roots.isEmpty else { continue }
            invalidate(branch, change: matched)
        }
    }

    private func invalidate(_ branch: Branch, change: DirectoryChange) {
        let path = branch.url.path
        branch.valid = false
        branch.dates = [:]
        if expanded.contains(path) {
            branch.schedule?.submit(change)
        } else {
            closed.removeAll { $0 == path }
            branches.removeValue(forKey: path)
        }
    }

    private func watch(_ branch: Branch) {
        branch.watchSetup?.cancel()
        let url = branch.url
        branch.watchSetup = Task { [weak self, weak branch] in
            let root = await Task.detached(priority: .userInitiated) { DirectoryEventRoot(url) }.value
            guard !Task.isCancelled, let root, let self, let branch, self.branches[url.path] === branch else { return }
            self.installWatch(for: branch, root: root)
        }
    }

    private func installWatch(for branch: Branch, root: DirectoryEventRoot) {
        branch.root = root
        let schedule = DirectoryRefreshSchedule(ready: { [weak branch] in branch?.read == nil },
                                                    perform: { [weak self, weak branch] change in
            guard let self, let branch, self.expanded.contains(branch.url.path) else { return }
            if !change.roots.isEmpty {
                branch.watcher = nil
                self.watch(branch)
            }
            self.load(branch)
        })
        branch.schedule = schedule
        branch.watcher = DirectoryListingStore.shared.watching(root) { [weak self, weak branch, weak schedule] events in
            guard let self, let branch, let schedule, branch.schedule === schedule, branch.watcher != nil,
                  self.branches[branch.url.path] === branch else { return }
            let relevant = events.filter { event in
                guard self.foldersOnly, !event.needsRescan else { return true }
                return !event.isFile || self.foldersSortByDate
            }
            let eventChange = DirectoryChange(events: relevant, root: root)
            if self.foldersOnly { DirectoryDisclosure.invalidate(eventChange) }
            let change = eventChange.matching(root, recursive: self.foldersOnly && self.foldersSortByDate)
            guard !change.paths.isEmpty || !change.roots.isEmpty else { return }
            self.invalidate(branch, change: change)
        }
    }

    private func load(_ branch: Branch, reportError: Bool = false, force: Bool = false) {
        cancelRead(branch)
        branch.error = nil
        let url = branch.url
        let hidden = showHidden
        let reader = reader
        let scope: DirectoryListingStore.Scope = foldersOnly ? .folders : .listing
        let watchSetup = branch.watchSetup
        branch.read = Task { [weak self, weak branch] in
            await watchSetup?.value
            guard !Task.isCancelled else { return }
            let result: Result<[FileEntry], Error>
            do {
                if let reader {
                    let cancel = CancellationFlag()
                    let entries = try await withTaskCancellationHandler {
                        try await Task.detached(priority: .userInitiated) { try reader(url, hidden, cancel) }.value
                    } onCancel: {
                        cancel.cancel()
                    }
                    result = .success(entries)
                } else {
                    let snapshot = try await DirectoryListingStore.shared.fetch(url, hidden: hidden, scope: scope, force: force)
                    result = .success(snapshot.entries)
                }
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, let self, let branch, self.branches[url.path] === branch,
                  self.expanded.contains(url.path) else { return }
            branch.read = nil
            switch result {
            case .success(let entries):
                branch.valid = branch.watcher != nil && branch.schedule?.hasPending != true
                if self.foldersOnly, reader == nil {
                    branch.unsorted = entries
                    // A collapse can cancel sorting after a refresh has replaced
                    // the input. Never reuse the previous listing as sorted.
                    branch.sortedBy = nil
                    self.sortBranch(branch)
                } else if branch.listing.map({ Set($0.entries) }) != Set(entries) {
                    branch.listing = Listing(entries: entries)
                }
            case .failure(let error):
                branch.listing = nil
                branch.unsorted = nil
                branch.error = error.localizedDescription
                if reportError { showError("无法展开目录", error.localizedDescription) }
            }
            if !self.foldersOnly || reader != nil || branch.error != nil { self.changed(url.path) }
            branch.schedule?.drain()
        }
    }

    private func sortBranch(_ branch: Branch) {
        guard let entries = branch.unsorted else { return }
        let order = order
        let known = branch.dates[order.criterion]
        let path = branch.url.path
        branch.read?.cancel()
        branch.read = Task { [weak self, weak branch] in
            let result = await Task.detached(priority: .userInitiated) {
                let dates = known ?? order.dates(for: entries)
                return (dates, order.sorted(entries, dates: dates))
            }.value
            guard !Task.isCancelled, let self, let branch, self.branches[path] === branch,
                  self.expanded.contains(path) else { return }
            // An invalidated branch may still be sorting when the tab changes
            // order. Release the read slot before discarding the stale result.
            branch.read = nil
            if branch.schedule?.hasPending == true {
                branch.schedule?.drain()
                return
            }
            guard self.order == order else { self.sortBranch(branch); return }
            branch.dates[order.criterion] = result.0
            branch.sortedBy = order
            if branch.listing?.entries != result.1 { branch.listing = Listing(entries: result.1) }
            self.changed(path)
            branch.schedule?.drain()
        }
    }
}
