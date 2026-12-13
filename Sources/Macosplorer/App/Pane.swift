import AppKit
import FileCore
import Observation

enum SearchScope: String, CaseIterable, Identifiable {
    case recursive = "搜索此文件夹及子文件夹", current = "筛选本层"
    var id: Self { self }
}

enum PaneViewMode: String, CaseIterable, Identifiable, Codable {
    case details = "详情列表", icons = "图标视图", columns = "分栏视图"
    var id: Self { self }
}

enum FileGrouping: String, CaseIterable, Codable {
    case none = "不分组", type = "按类型分组"

    func title(for entry: FileEntry) -> String? {
        self == .type ? entry.type : nil
    }
}

enum DetailColumn: String, CaseIterable, Codable, Sendable {
    case check, name, type, size, modified, created, accessed, fileExtension, tags, allocated, location
    case lastOpened, added, parent, path, application, owner, group, permissions, label, comment, version, summary, rating

    var title: String {
        switch self {
        case .check: "☐"
        case .name: DirectorySort.name.rawValue
        case .type: DirectorySort.type.rawValue
        case .size: DirectorySort.size.rawValue
        case .modified: DirectorySort.modified.rawValue
        case .created: "创建时间"
        case .accessed: "访问时间"
        case .fileExtension: "扩展名"
        case .tags: "Finder 标签"
        case .allocated: "磁盘占用"
        case .location: DirectorySort.location.rawValue
        case .lastOpened: "上次打开日期"
        case .added: "添加日期"
        case .parent: "上级"
        case .path: "路径"
        case .application: "应用程序"
        case .owner: "所有者"
        case .group: "组别"
        case .permissions: "访问权限"
        case .label: "标牌"
        case .comment: "注释"
        case .version: "版本"
        case .summary: "简介"
        case .rating: "评价"
        }
    }

    var width: CGFloat {
        switch self {
        case .check: 28
        case .name: 256
        case .type: 104
        case .size: 76
        case .modified, .created, .accessed, .lastOpened, .added: 131
        case .fileExtension: 82
        case .tags: 143
        case .allocated: 96
        case .location, .path, .comment, .summary: 210
        case .parent, .application, .owner, .group: 130
        case .permissions, .label, .version, .rating: 96
        }
    }

    var minimumWidth: CGFloat {
        switch self {
        case .check: 28
        case .name: 145
        case .type: 70
        case .size: 58
        case .modified, .created, .accessed, .lastOpened, .added: 90
        case .fileExtension: 56
        case .tags, .allocated, .owner, .group, .permissions, .label, .version, .rating: 70
        case .location, .path, .comment, .summary: 120
        case .parent, .application: 80
        }
    }

    static let optionalColumns = allCases.filter { $0 != .check && $0 != .name }
    static let defaultColumns: Set<Self> = [.type, .size, .modified]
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
    private var folderOrder = (sort: DirectorySort.name, ascending: true)
    private var recentFilesOrder: (sort: DirectorySort, ascending: Bool)?
    var sort: DirectorySort { (isRecentFiles ? recentFilesOrder : folderOrder)?.sort ?? .name }
    var ascending: Bool { (isRecentFiles ? recentFilesOrder : folderOrder)?.ascending ?? true }
    var sortsByRecentAccess: Bool { isRecentFiles && recentFilesOrder == nil }
    private(set) var grouping = FileGrouping.none
    var columnOverride: Set<DetailColumn>?
    var visibleColumns: Set<DetailColumn> {
        get {
            if let columnOverride { return columnOverride }
            if let preferred = Library.shared.settings.detailColumns { return preferred }
            if isRecentFiles { return DetailColumn.defaultColumns.union([.location, .lastOpened]) }
            return showsSource ? DetailColumn.defaultColumns.union([.location]) : DetailColumn.defaultColumns
        }
        set { columnOverride = newValue }
    }
    @ObservationIgnored var columnWidths: [DetailColumn: CGFloat] = [:]
    var filter = ""
    private var folderSearchScope: SearchScope = .recursive
    var scope: SearchScope { filtersCurrentItemsOnly ? .current : folderSearchScope }
    private(set) var advancedSearch: AdvancedSearch?
    private(set) var smartFolderID: UUID?
    private(set) var searching = false
    private(set) var searchStopped = false
    private(set) var skipped = 0
    private(set) var loading = false
    private(set) var listingRevision = 0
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
    struct HistoryLocation: Equatable {
        var location: LocationReference? = nil
        var resourceLibraryID: UUID? = nil
        var remote: RemoteLocation? = nil
        var recentFiles = false

        @MainActor var title: String {
            if let remote {
                let name = Library.shared.remoteMappings.first { $0.id == remote.mappingID }?.name ?? "远程位置"
                return name + " · " + remote.path.absolute
            }
            if let resourceLibraryID {
                return Library.shared.resourceLibraries.first { $0.id == resourceLibraryID }?.name ?? "资料库"
            }
            return recentFiles ? "最近访问" : location?.url.path ?? "个人目录"
        }
    }
    private var history: [HistoryLocation]
    private var index = 0
    @ObservationIgnored private var listing = 0
    @ObservationIgnored private var recentFilesQuery: RecentFilesQuery?
    @ObservationIgnored private var recentFilesRead: CancellationFlag?
    @ObservationIgnored private var searchGeneration = 0
    @ObservationIgnored private var searchFlag: CancellationFlag?
    @ObservationIgnored private var watchers: [DirectoryEvents] = []
    @ObservationIgnored private var refreshTimer: Task<Void, Never>?
    @ObservationIgnored private var scheduledSearch: Task<Void, Never>?
    @ObservationIgnored private var showHidden = false

    convenience init(location: LocationReference?, showHidden: Bool) {
        self.init(initial: HistoryLocation(location: location), showHidden: showHidden)
    }

    init(initial: HistoryLocation, showHidden: Bool) {
        location = initial.location
        isRecentFiles = initial.recentFiles
        resourceLibraryID = initial.resourceLibraryID
        remoteLocation = initial.remote
        history = [initial]
        self.showHidden = showHidden
        observeLocation()
    }

    private(set) var resourceLibraryID: UUID?
    private(set) var isRecentFiles = false
    var filtersCurrentItemsOnly: Bool { resourceLibraryID != nil || isRecentFiles }
    private(set) var remoteLocation: RemoteLocation?
    private(set) var remoteRefreshTimes: [RemoteLocation: Date] = [:]
    var remoteRows: [RemoteDirectoryEntry] = []
    var remoteSelection: Set<RemotePath> = []
    func visibleRemoteRows(showHidden: Bool) -> [RemoteDirectoryEntry] {
        remoteRows.filter { showHidden || !$0.name.hasPrefix(".") }
    }
    private(set) var remoteRevision = 0
    var remoteMapping: RemoteMapping? { Library.shared.remoteMappings.first { $0.id == remoteLocation?.mappingID } }
    private(set) var missingLibraryMembers: [String] = []
    var resourceLibrary: ResourceLibrary? { Library.shared.resourceLibraries.first { $0.id == resourceLibraryID } }
    var title: String {
        if isRecentFiles { return "最近访问" }
        if let remoteLocation { return remoteLocation.path == remoteMapping?.remoteRoot ? remoteMapping?.name ?? remoteLocation.path.name : remoteLocation.path.name }
        return resourceLibrary?.name ?? (resourceLibraryID == nil ? location?.name ?? "主页" : "资料库")
    }
    var isHome: Bool { !isRecentFiles && resourceLibraryID == nil && location == nil && remoteLocation == nil }
    var showsSource: Bool { isSearch || filtersCurrentItemsOnly }
    var canBack: Bool { index > 0 }
    var canForward: Bool { index + 1 < history.count }
    var currentHistoryLocation: HistoryLocation { history[index] }
    var historyBack: [(Int, HistoryLocation)] {
        history.enumerated().prefix(index).reversed().map { ($0.offset, $0.element) }
    }
    var historyForward: [(Int, HistoryLocation)] {
        history.enumerated().dropFirst(index + 1).map { ($0.offset, $0.element) }
    }
    var query: String { filter.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasSearch: Bool { advancedSearch != nil || !query.isEmpty }
    var isSearch: Bool { !filtersCurrentItemsOnly && (advancedSearch != nil || (!query.isEmpty && scope == .recursive)) }
    var selected: [FileEntry] { rows.filter { selection.contains($0.id) } }
    var writable: Bool {
        guard let directory else { return false }
        if SMBMount.covering(directory)?.readOnly == true { return false }
        return !((try? directory.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false)
            && FileManager.default.isWritableFile(atPath: directory.path)
    }

    func navigate(_ location: LocationReference?, selecting: Set<String> = []) {
        navigate(HistoryLocation(location: location), selecting: selecting)
    }

    func navigateToRecentFiles() {
        let next = HistoryLocation(recentFiles: true)
        if isRecentFiles { reload() }
        else { navigate(next, selecting: []) }
    }

    func navigate(toLibrary id: UUID) {
        navigate(HistoryLocation(resourceLibraryID: id), selecting: [])
    }

    func navigate(remote: RemoteLocation) {
        navigate(HistoryLocation(remote: remote), selecting: [])
    }

    func showRemoteContents(_ contents: [RemoteDirectoryEntry], at location: RemoteLocation, refreshed: Date = Date()) {
        guard remoteLocation == location else { return }
        remoteRows = contents
        remoteSelection.formIntersection(contents.map(\.path))
        remoteRefreshTimes[location] = refreshed
    }

    func navigate(_ location: HistoryLocation, selecting: Set<String> = []) {
        if history[index] != location {
            history = Array(history.prefix(index + 1)) + [location]
            index = history.count - 1
        }
        show(location, selecting: selecting)
    }

    func jump(_ position: Int) {
        guard history.indices.contains(position), position != index else { return }
        index = position
        show(history[position], selecting: [])
    }

    func up() {
        if let remoteLocation, let remoteMapping, let parent = remoteLocation.path.parent() {
            navigate(remote: RemoteLocation(mappingID: remoteLocation.mappingID, path: parent,
                                            independent: parent.relative(to: remoteMapping.remoteRoot) == nil ? true : nil))
            return
        }
        guard let directory, directory.path != "/" else { return }
        navigate(LocationReference(directory.deletingLastPathComponent()))
    }

    private func show(_ location: HistoryLocation, selecting: Set<String>) {
        isRecentFiles = location.recentFiles
        resourceLibraryID = location.resourceLibraryID
        remoteLocation = location.remote
        remoteRows = []
        remoteSelection = []
        self.location = location.location
        missingLibraryMembers = []
        refreshTimer?.cancel()
        searchGeneration += 1
        searchFlag?.cancel()
        scheduledSearch?.cancel()
        ordinarySelection = nil
        savedOffsets = nil
        offsets = [:]
        scrollRequest += 1
        filter = ""
        advancedSearch = nil
        smartFolderID = nil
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

    func refreshVolumes() {
        observeLocation()
        if isSearch && !searchStopped && directory != nil { beginSearch(keepResults: true) }
    }

    private func observeLocation() {
        watchers = []
        if resourceLibraryID != nil { location = resourceLibrary?.destination }
        directory = location?.availableURL.flatMap { url in
            if location?.volume?.smbURL != nil { return url }
            do {
                guard try FileIdentity(url, follow: true).directory else { return nil }
                return url
            } catch let error as NSError
                where error.domain == NSPOSIXErrorDomain && [Int(ENOENT), Int(ENOTDIR)].contains(error.code) {
                return nil
            } catch {
                return url
            }
        }
        reload()
        let watched = resourceLibrary?.members.compactMap(\.availableURL) ?? [directory].compactMap { $0 }
        watchers = watched.compactMap { url in
            DirectoryEvents(path: url.path) { [weak self] in
                Task { @MainActor in
                    FolderSizeCache.shared.invalidate(in: url)
                    self?.scheduleRefresh()
                }
            }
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
        recentFilesQuery?.cancel()
        recentFilesQuery = nil
        recentFilesRead?.cancel()
        recentFilesRead = nil
        listing += 1
        if remoteLocation != nil {
            loading = false
            remoteRevision += 1
            return
        }
        let version = listing
        if isRecentFiles {
            reloadRecentFiles(version: version)
            return
        }
        if resourceLibraryID != nil {
            reloadLibrary(version: version)
            return
        }
        let networkVolume = location?.volume?.smbURL != nil ? location?.volume : nil
        guard let directory = directory ?? (networkVolume == nil ? nil : location?.availableURL) else {
            loading = false
            invalidateSearchResults()
            if let location { message = "「\(location.name)」离线 · \(location.url.path)" }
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
                self.listingRevision += 1
                switch result {
                case .success(let items):
                    if let mount = networkVolume {
                        Library.shared.interruptedNetworkMounts.remove(mount.root.path)
                        self.directory = directory
                    }
                    self.message = nil
                    self.directoryRows = items
                case .failure(let error):
                    let interrupted = networkVolume != nil && SMBMount.connectionInterrupted(error)
                    if interrupted, let mount = networkVolume {
                        Library.shared.interruptedNetworkMounts.insert(mount.root.path)
                        self.invalidateSearchResults()
                    }
                    if networkVolume != nil, SMBMount.directoryMissing(error), let location = self.location {
                        self.directory = nil
                        self.invalidateSearchResults()
                        self.message = "「\(location.name)」离线 · \(location.url.path)"
                    } else {
                        self.message = "\(interrupted ? "网络连接已中断" : "无法读取") \(directory.path)\n\(error.localizedDescription)"
                    }
                    self.directoryRows = []
                }
                self.updateRows(keepSelection: self.isSearch)
            }
        }
    }

    private func reloadRecentFiles(version: Int) {
        loading = true
        message = nil
        let query = RecentFilesQuery()
        recentFilesQuery = query
        let showHidden = showHidden
        query.start { [weak self] result in
            guard let self, self.listing == version else { return }
            self.recentFilesQuery = nil
            switch result {
            case .success(let urls):
                let cancel = CancellationFlag()
                self.recentFilesRead = cancel
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    var seen = Set<URL>()
                    var files: [FileEntry] = []
                    for url in urls {
                        guard !cancel.isCancelled, self != nil else { return }
                        guard seen.insert(url).inserted,
                              showHidden || !url.lastPathComponent.hasPrefix("."),
                              let entry = try? FileEntry(url), !entry.isDirectory, !entry.isPackage,
                              showHidden || (try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden) != true
                        else { continue }
                        files.append(entry)
                    }
                    Task { @MainActor in
                        guard let self, self.listing == version else { return }
                        self.recentFilesRead = nil
                        self.directoryRows = files
                        self.listingRevision += 1
                        self.loading = false
                        self.updateRows()
                    }
                }
            case .failure(let error):
                self.loading = false
                self.message = error.localizedDescription
            }
        }
    }

    private func reloadLibrary(version: Int) {
        guard let library = resourceLibrary else {
            let message = "资料库已移除。"
            self.message = message
            rows = []
            loading = false
            return
        }
        let showHidden = showHidden
        loading = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = library.contents(showHidden: showHidden)
            Task { @MainActor in
                guard let self, self.listing == version else { return }
                self.directoryRows = result.rows
                self.missingLibraryMembers = result.missing
                self.listingRevision += 1
                self.loading = false
                self.message = nil
                self.updateRows()
            }
        }
    }

    func setSort(_ sort: DirectorySort, ascending: Bool, byRecentAccess: Bool = false) {
        let useRecentAccess = isRecentFiles && byRecentAccess
        guard sortsByRecentAccess != useRecentAccess || self.sort != sort || self.ascending != ascending else { return }
        if isRecentFiles {
            recentFilesOrder = useRecentAccess ? nil : (sort, ascending)
        } else {
            folderOrder = (sort, ascending)
        }
        updateRows()
    }

    func setGrouping(_ grouping: FileGrouping) {
        guard self.grouping != grouping else { return }
        self.grouping = grouping
        updateRows()
    }

    func applySearch(_ value: String, scope nextScope: SearchScope? = nil) {
        advancedSearch = nil
        smartFolderID = nil
        if !filtersCurrentItemsOnly, let nextScope { folderSearchScope = nextScope }
        filter = value
        updateSearch()
    }

    func applyAdvancedSearch(_ criteria: AdvancedSearch, savedID: UUID?) {
        advancedSearch = criteria
        smartFolderID = savedID
        folderSearchScope = .recursive
        filter = criteria.name
        updateSearch()
    }

    private func updateSearch() {
        guard hasSearch else {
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

    private func invalidateSearchResults() {
        scheduledSearch?.cancel()
        stopSearch(markStopped: searchStopped)
        searchRows = []
        skipped = 0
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
        let criteria = advancedSearch
        let showHidden = showHidden
        searchFlag = cancel
        searching = true
        if !keepResults { searchRows = []; skipped = 0; updateRows() }
        let (events, continuation) = AsyncStream<SearchEvent>.makeStream()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { continuation.finish() }
            do {
                let report: ([FileEntry], Int) -> Void = { continuation.yield(.batch($0, $1)) }
                let skipped: Int
                if let criteria {
                    skipped = try DirectoryReader.search(in: directory, criteria: criteria, showHidden: showHidden,
                                                         cancel: cancel, onBatch: report)
                } else {
                    skipped = try DirectoryReader.search(in: directory, query: query, showHidden: showHidden,
                                                         cancel: cancel, onBatch: report)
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
        let folderSizes = sort == .size && Library.shared.settings.cachesFolderSizes == true
            ? FolderSizeCache.shared.cachedSizes : [:]
        let ordered = sortsByRecentAccess ? values : sort.order(values, ascending: ascending, folderSizes: folderSizes)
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
            selection.formUnion(arrived)
            pendingSelection.subtract(arrived)
            revealSelection += 1
        }
    }

    func folderSizeDidChange() {
        if sort == .size { updateRows(keepSelection: true) }
    }

    func select(_ url: URL) {
        select(paths: [url.path])
    }

    func conditionCandidates(includeFilteredOut: Bool) -> [FileEntry] {
        includeFilteredOut ? directoryRows : rows
    }

    func selectMatching(_ ids: Set<String>, append: Bool, includeFilteredOut: Bool) {
        let previous = selection
        if includeFilteredOut && hasSearch { applySearch("") }
        selection = append ? previous.union(ids) : ids
        revealSelection += 1
    }

    func select(paths: Set<String>) {
        selection.removeAll()
        pendingSelection = paths
        updateRows()
    }
}
