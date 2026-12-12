import AppKit
import FileCore
import Observation

enum SearchScope: String, CaseIterable, Identifiable {
    case recursive = "搜索此文件夹及子文件夹", current = "筛选本层"
    var id: Self { self }
}

enum PaneViewMode: String, CaseIterable, Identifiable {
    case details = "详情列表", icons = "图标视图"
    var id: Self { self }
}

enum FileGrouping: String, CaseIterable {
    case none = "不分组", type = "按类型分组"

    func title(for entry: FileEntry) -> String? {
        self == .type ? entry.type : nil
    }
}

enum DetailColumn: String, CaseIterable {
    case check, name, type, size, modified, location

    var title: String {
        switch self {
        case .check: "☐"
        case .name: DirectorySort.name.rawValue
        case .type: DirectorySort.type.rawValue
        case .size: DirectorySort.size.rawValue
        case .modified: DirectorySort.modified.rawValue
        case .location: DirectorySort.location.rawValue
        }
    }

    var width: CGFloat {
        switch self {
        case .check: 28
        case .name: 256
        case .type: 104
        case .size: 76
        case .modified: 131
        case .location: 210
        }
    }

    var minimumWidth: CGFloat {
        switch self {
        case .check: 28
        case .name: 145
        case .type: 70
        case .size: 58
        case .modified: 90
        case .location: 120
        }
    }

    static let optionalColumns: [Self] = [.type, .size, .modified]
}

@MainActor
@Observable
final class Pane: Identifiable {
    let id = UUID()
    private(set) var location: LocationReference?
    private(set) var directory: URL?
    private(set) var rows: [FileEntry] = []
    var selection: Set<String> = []
    var viewMode: PaneViewMode = .details
    var sort: DirectorySort = .name
    var ascending = true
    private(set) var grouping = FileGrouping.none
    var visibleColumns = Set(DetailColumn.optionalColumns)
    @ObservationIgnored var columnWidths: [DetailColumn: CGFloat] = [:]
    var filter = ""
    var scope: SearchScope = .recursive
    private(set) var searching = false
    private(set) var searchStopped = false
    private(set) var skipped = 0
    private(set) var loading = false
    private(set) var message: String?
    var pendingSelection: Set<String> = []
    var revealSelection = 0
    var scrollRequest = 0
    var renameRequest = 0
    @ObservationIgnored var renameItem: FileReference?
    var focusRequest = 0
    @ObservationIgnored var offsets: [PaneViewMode: CGPoint] = [:]
    @ObservationIgnored private var directoryRows: [FileEntry] = []
    @ObservationIgnored private var searchRows: [FileEntry] = []
    @ObservationIgnored private var ordinarySelection: Set<String>?
    @ObservationIgnored private var savedOffsets: [PaneViewMode: CGPoint]?
    private var history: [LocationReference?]
    private var index = 0
    @ObservationIgnored private var listing = 0
    @ObservationIgnored private var searchGeneration = 0
    @ObservationIgnored private var searchFlag: CancellationFlag?
    @ObservationIgnored private var watcher: DirectoryEvents?
    @ObservationIgnored private var refreshTimer: Task<Void, Never>?
    @ObservationIgnored private var scheduledSearch: Task<Void, Never>?
    @ObservationIgnored private var showHidden = false

    init(location: LocationReference?, showHidden: Bool) {
        self.location = location
        self.history = [location]
        self.showHidden = showHidden
        observeLocation()
    }

    var isHome: Bool { location == nil }
    var canBack: Bool { index > 0 }
    var canForward: Bool { index + 1 < history.count }
    var historyBack: [(Int, LocationReference?)] {
        history.enumerated().prefix(index).reversed().map { ($0.offset, $0.element) }
    }
    var historyForward: [(Int, LocationReference?)] {
        history.enumerated().dropFirst(index + 1).map { ($0.offset, $0.element) }
    }
    var query: String { filter.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isSearch: Bool { !query.isEmpty && scope == .recursive }
    var selected: [FileEntry] { rows.filter { selection.contains($0.id) } }
    var writable: Bool {
        guard let directory else { return false }
        return !((try? directory.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false)
            && FileManager.default.isWritableFile(atPath: directory.path)
    }

    func navigate(_ location: LocationReference?, selecting: Set<String> = []) {
        if self.location != location {
            history = Array(history.prefix(index + 1)) + [location]
            index = history.count - 1
        }
        show(location, selecting: selecting)
    }

    func jump(_ position: Int) {
        guard history.indices.contains(position), position != index else { return }
        index = position
        show(history[position])
    }

    func up() {
        guard let directory, directory.path != "/" else { return }
        navigate(LocationReference(directory.deletingLastPathComponent()))
    }

    private func show(_ location: LocationReference?, selecting: Set<String>) {
        self.location = location
        searchGeneration += 1
        searchFlag?.cancel()
        scheduledSearch?.cancel()
        ordinarySelection = nil
        savedOffsets = nil
        offsets = [:]
        scrollRequest += 1
        filter = ""
        skipped = 0
        searchStopped = false
        searching = false
        message = nil
        directoryRows = []
        searchRows = []
        rows = []
        selection = []
        pendingSelection = selecting
        observeLocation()
    }

    private func show(_ location: LocationReference?) { show(location, selecting: []) }

    func refreshVolumes() {
        observeLocation()
        if isSearch { beginSearch() }
    }

    private func observeLocation() {
        watcher = nil
        directory = location?.availableURL
        reload()
        guard let url = directory else { return }
        watcher = DirectoryEvents(path: url.path) { [weak self] in
            Task { @MainActor in self?.scheduleRefresh() }
        }
    }

    private func scheduleRefresh() {
        refreshTimer?.cancel()
        refreshTimer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            self.reload()
            if self.isSearch && !self.searchStopped { self.beginSearch(keepResults: true) }
        }
    }

    func setHidden(_ value: Bool) {
        guard showHidden != value else { return }
        showHidden = value
        reload()
        if isSearch { beginSearch() }
    }

    func reload() {
        listing += 1
        let version = listing
        guard let directory else {
            loading = false
            if let location { message = "「\(location.volume?.name ?? location.name)」离线 · \(location.url.path)" }
            rows = []
            return
        }
        let showHidden = showHidden
        loading = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try DirectoryReader.entries(in: directory, showHidden: showHidden) }
            Task { @MainActor in
                guard let self, self.listing == version else { return }
                self.loading = false
                switch result {
                case .success(let items):
                    self.message = nil
                    self.directoryRows = items
                case .failure(let error):
                    self.message = "无法读取 \(directory.path)\n\(error.localizedDescription)"
                    self.directoryRows = []
                }
                self.updateRows(keepSelection: self.isSearch)
            }
        }
    }

    func setSort(_ sort: DirectorySort, ascending: Bool) {
        guard self.sort != sort || self.ascending != ascending else { return }
        self.sort = sort
        self.ascending = ascending
        updateRows()
    }

    func setGrouping(_ grouping: FileGrouping) {
        guard self.grouping != grouping else { return }
        self.grouping = grouping
        updateRows()
    }

    func applySearch(_ value: String, scope nextScope: SearchScope? = nil) {
        if let nextScope { scope = nextScope }
        filter = value
        guard !query.isEmpty else {
            scheduledSearch?.cancel()
            stopSearch(markStopped: false)
            searchRows = []
            skipped = 0
            if let ordinarySelection { selection = ordinarySelection }
            ordinarySelection = nil
            if let savedOffsets { offsets = savedOffsets }
            self.savedOffsets = nil
            updateRows()
            scrollRequest += 1
            return
        }
        if ordinarySelection == nil {
            ordinarySelection = selection
            savedOffsets = offsets
            offsets = [:]
        }
        if isSearch {
            stopSearch(markStopped: false)
            let next = searchGeneration
            searching = true
            searchRows = []
            skipped = 0
            updateRows()
            scheduledSearch?.cancel()
            scheduledSearch = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, let self, self.searchGeneration == next else { return }
                self.beginSearch()
            }
        } else {
            scheduledSearch?.cancel()
            stopSearch(markStopped: false)
            updateRows()
        }
    }

    func stopSearch(markStopped: Bool = true) {
        searchGeneration += 1
        searchFlag?.cancel()
        searchFlag = nil
        searching = false
        searchStopped = markStopped
    }

    private enum SearchEvent: Sendable {
        case batch([FileEntry], Int), end(Int), error(String)
    }

    private func beginSearch(keepResults: Bool = false) {
        guard isSearch, let directory else { searching = false; return }
        stopSearch(markStopped: false)
        let version = searchGeneration
        let cancel = CancellationFlag()
        let query = query
        let showHidden = showHidden
        searchFlag = cancel
        searching = true
        if !keepResults { searchRows = []; skipped = 0; updateRows() }
        let (events, continuation) = AsyncStream<SearchEvent>.makeStream()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { continuation.finish() }
            do {
                let skipped = try DirectoryReader.search(in: directory, query: query, showHidden: showHidden, cancel: cancel) {
                    continuation.yield(.batch($0, $1))
                }
                continuation.yield(.end(skipped))
            } catch is CancellationError {
                return
            } catch {
                continuation.yield(.error(error.localizedDescription))
            }
        }
        Task { [weak self] in
            var received: [FileEntry] = []
            var lastUpdate = Date.distantPast
            for await event in events {
                guard let self, self.searchGeneration == version else { return }
                switch event {
                case .batch(let batch, let count):
                    received.append(contentsOf: batch)
                    self.skipped = count
                    if !keepResults && Date().timeIntervalSince(lastUpdate) > 0.12 {
                        self.searchRows = received
                        self.updateRows()
                        lastUpdate = Date()
                    }
                case .end(let count):
                    self.searchRows = received
                    self.skipped = count
                    self.searching = false
                    self.updateRows()
                case .error(let description):
                    self.message = description
                    self.searching = false
                }
            }
        }
    }

    private func updateRows(keepSelection: Bool = false) {
        let source = isSearch ? searchRows : directoryRows
        let values = scope == .current && !query.isEmpty ? source.filter {
            DirectoryReader.matches($0.name, query: query)
        } : source
        let ordered = sort.order(values, ascending: ascending)
        if grouping == .type {
            let groups = Dictionary(grouping: ordered, by: \.type)
            rows = groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .flatMap { groups[$0] ?? [] }
        } else {
            rows = ordered
        }
        let visible = Set(rows.map(\.id))
        if !keepSelection { selection.formIntersection(visible) }
        let arrived = pendingSelection.intersection(visible)
        if !arrived.isEmpty {
            selection = arrived
            pendingSelection.subtract(arrived)
            revealSelection += 1
        }
    }

    func select(_ url: URL) {
        pendingSelection = [url.path]
        updateRows()
    }
}
