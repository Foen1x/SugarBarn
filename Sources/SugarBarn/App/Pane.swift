import AppKit
import FileCore
import Observation

enum SearchScope: String, CaseIterable, Identifiable {
    case recursive = "搜索此文件夹及子文件夹", current = "筛选本层"
    var id: Self { self }
}

enum PaneViewMode: String, CaseIterable, Identifiable, Codable {
    case dualBrowse = "双窗浏览", directoryTree = "fileTree", details = "详情列表", icons = "图标视图", columns = "分栏视图"
    var id: Self { self }
    var title: String {
        switch self {
        case .dualBrowse: "目录浏览"
        case .directoryTree: "目录树"
        default: rawValue
        }
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        let mode = try value.decode(String.self)
        if mode == "目录树" { self = .dualBrowse }
        else if let decoded = Self(rawValue: mode) { self = decoded }
        else { throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown file view mode: \(mode)") }
    }
}

enum FileGrouping: String, CaseIterable, Codable, Sendable {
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
    var directorySort: DirectorySort? { DirectorySort(rawValue: title) }
}

@MainActor
@Observable
final class Pane: Identifiable {
    let id = UUID()
    private(set) var location: LocationReference?
    private(set) var directory: URL?
    private(set) var presentation = RowPresentation()
    var rows: [FileEntry] { presentation.rows }
    private(set) var rowsRevision = 0

    struct RowPresentation: Sendable {
        var rows: [FileEntry] = []
        var indexes: [String: Int] = [:]
        var treeRows: [String: TreeRow]? = nil
        var treeUpdate: TreeUpdate?
        fileprivate var treeSort: TreeSortCache?
    }

    struct TreeUpdate: Sendable {
        let parent: String
        let fromRevision: Int
    }

    struct TreeRow: Sendable {
        let depth: Int
        let expanded: Bool
    }

    fileprivate struct RowOrder: Equatable, Sendable {
        let sort: DirectorySort?
        let column: DetailColumn?
        let ascending: Bool
        let folderSizes: [String: Int64]

        func apply(to entries: [FileEntry]) -> [FileEntry] {
            if let column { return FileDetailMetadata.order(entries, by: column, ascending: ascending) }
            return sort?.order(entries, ascending: ascending, folderSizes: folderSizes, foldersFirst: true) ?? entries
        }
    }

    fileprivate struct TreeSortCache: Sendable {
        let order: RowOrder
        let rootRevision: Int
        let root: [FileEntry]
        var branches: [UUID: [FileEntry]]
    }

    private struct RowRequest: Sendable {
        let revision: Int
        let source: [FileEntry]
        let filter: String
        let order: RowOrder
        let grouping: FileGrouping
        let keepSelection: Bool
        let expandedDirectories: [String: DirectoryOutline.Listing]?
        let cachedVersions: Set<UUID>
        let rootRevision: Int
        let treeCache: TreeSortCache?
        let treeUpdate: TreeUpdate?

        func prepare() -> RowPresentation {
            let matching = filter.isEmpty ? source : source.filter { DirectoryReader.matches($0.name, query: filter) }
            if let expandedDirectories {
                let previous = treeCache?.order == order ? treeCache : nil
                let root = previous.flatMap { $0.rootRevision == rootRevision ? $0.root : nil } ?? order.apply(to: matching)
                var sorted = previous?.branches.filter { cachedVersions.contains($0.key) } ?? [:]
                var rows: [FileEntry] = []
                var indexes: [String: Int] = [:]
                var treeRows: [String: TreeRow] = [:]
                func append(_ entries: [FileEntry], depth: Int) {
                    for entry in entries where indexes[entry.id] == nil {
                        let children = expandedDirectories[entry.id]
                        indexes[entry.id] = rows.count
                        rows.append(entry)
                        treeRows[entry.id] = TreeRow(depth: depth, expanded: children != nil)
                        if let children {
                            let entries = sorted[children.version] ?? order.apply(to: children.entries)
                            sorted[children.version] = entries
                            append(entries, depth: depth + 1)
                        }
                    }
                }
                append(root, depth: 0)
                return RowPresentation(rows: rows, indexes: indexes, treeRows: treeRows, treeUpdate: treeUpdate,
                                       treeSort: TreeSortCache(order: order, rootRevision: rootRevision, root: root, branches: sorted))
            }
            var sortedRows = order.apply(to: matching)
            if grouping == .type {
                let folders = sortedRows.filter(\.browsable)
                let groups = Dictionary(grouping: sortedRows.filter { !$0.browsable }, by: \.type)
                let types = groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                sortedRows = folders + types.flatMap { groups[$0] ?? [] }
            }
            let indexes = Dictionary(sortedRows.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
            return RowPresentation(rows: sortedRows, indexes: indexes)
        }

    }
    var selection: Set<String> = []
    var viewMode: PaneViewMode = .dualBrowse {
        didSet {
            guard oldValue != viewMode else { return }
            if viewMode != .directoryTree { outline.reset() }
            updateRows()
        }
    }
    var dualBrowseRoot: URL? {
        guard let directory, remoteLocation == nil, !filtersCurrentItemsOnly else { return nil }
        if let root = currentHistoryLocation.browseRoot?.availableURL,
           Self.isWithin(directory, root: root) { return root }
        return directory
    }
    var showsDualBrowse: Bool { viewMode == .dualBrowse && dualBrowseRoot != nil }
    var directoryTreeOrder = DirectoryTreeOrder()
    var showsFileTree: Bool { viewMode == .directoryTree && directory != nil && remoteLocation == nil && !showsSource && !hasSearch }
    private struct Order {
        var sort = DirectorySort.name
        var ascending = true
        var column: DetailColumn?
    }
    private var folderOrder = Order()
    private var recentFilesOrder: Order?
    var sort: DirectorySort { (isRecentFiles ? recentFilesOrder : folderOrder)?.sort ?? .name }
    var ascending: Bool { (isRecentFiles ? recentFilesOrder : folderOrder)?.ascending ?? true }
    var sortColumn: DetailColumn? { (isRecentFiles ? recentFilesOrder : folderOrder)?.column }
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
    @ObservationIgnored private var rowRequestRevision = 0
    @ObservationIgnored private var preparingRows = false
    @ObservationIgnored private var pendingRows: RowRequest?
    @ObservationIgnored private lazy var outline: DirectoryOutline = {
        let outline = DirectoryOutline()
        outline.didChange = { [weak self] path in self?.updateRows(changedBranch: path) }
        return outline
    }()
    @ObservationIgnored private let directoryWorker = DispatchQueue(label: "com.sugarbarn.directory-read", qos: .userInitiated)
    @ObservationIgnored private var directoryRead: CancellationFlag?
    @ObservationIgnored private var readingDirectory: URL?
    @ObservationIgnored private var reloadAgain = false
    @ObservationIgnored private var publishingListing = false
    @ObservationIgnored private var directoryNeedsRefresh = false
    @ObservationIgnored private var searchNeedsRefresh = false
    @ObservationIgnored private var completingSearch = false
    @ObservationIgnored private var observing = true
    @ObservationIgnored private var evicted = false
    @ObservationIgnored private var needsObservation = true
    @ObservationIgnored private var restoreScroll = false
    @ObservationIgnored private var directoryRowsRevision = 0
    @ObservationIgnored private var directoryRows: [FileEntry] = [] {
        didSet { directoryRowsRevision += 1 }
    }
    @ObservationIgnored private var searchRows: [FileEntry] = []
    @ObservationIgnored private var ordinarySelection: Set<String>?
    @ObservationIgnored private var savedOffsets: [PaneViewMode: CGPoint]?
    struct HistoryLocation: Equatable {
        var location: LocationReference? = nil
        var resourceLibraryID: UUID? = nil
        var remote: RemoteLocation? = nil
        var recentFiles = false
        var browseRoot: LocationReference? = nil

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
    @ObservationIgnored private var folderSizeUpdate: Task<Void, Never>?
    @ObservationIgnored private var showHidden = false

    convenience init(location: LocationReference?, showHidden: Bool) {
        self.init(initial: HistoryLocation(location: location), showHidden: showHidden)
    }

    init(initial: HistoryLocation, showHidden: Bool, observing: Bool = true) {
        location = initial.location
        isRecentFiles = initial.recentFiles
        resourceLibraryID = initial.resourceLibraryID
        remoteLocation = initial.remote
        history = [initial]
        self.showHidden = showHidden
        self.observing = observing
        if observing { observeLocation() }
        else { directory = location?.availableURL }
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
    var selected: [FileEntry] {
        selection.compactMap { presentation.indexes[$0] }.sorted().map { rows[$0] }
    }
    var writable: Bool {
        guard let directory else { return false }
        if SMBMount.covering(directory)?.readOnly == true { return false }
        return !((try? directory.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false)
            && FileManager.default.isWritableFile(atPath: directory.path)
    }

    func navigate(_ location: LocationReference?, selecting: Set<String> = [], startsBrowseRoot: Bool = false) {
        let previous = currentHistoryLocation.browseRoot ?? currentHistoryLocation.location
        let root: LocationReference?
        if !startsBrowseRoot, let location, let previous, Self.isWithin(location.url, root: previous.url) {
            root = previous
        } else {
            root = nil
        }
        navigate(HistoryLocation(location: location, browseRoot: root == location ? nil : root), selecting: selecting)
    }

    private static func isWithin(_ url: URL, root: URL) -> Bool {
        url.pathComponents.starts(with: root.pathComponents) ||
            url.resolvingSymlinksInPath().pathComponents.starts(with: root.resolvingSymlinksInPath().pathComponents)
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
        outline.reset()
        isRecentFiles = location.recentFiles
        resourceLibraryID = location.resourceLibraryID
        remoteLocation = location.remote
        remoteRows = []
        remoteSelection = []
        self.location = location.location
        missingLibraryMembers = []
        refreshTimer?.cancel()
        stopSearch(markStopped: false)
        scheduledSearch?.cancel()
        ordinarySelection = nil
        savedOffsets = nil
        offsets = [:]
        restoreScroll = false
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
        clearPresentation()
        selection = []
        pendingSelection = selecting
        stopListing()
        watchers = []
        needsObservation = true
        if observing { observeLocation() }
        else { directory = self.location?.availableURL }
    }

    func setObserving(_ value: Bool) {
        guard observing != value else { return }
        observing = value
        if value {
            outline.refresh(showHidden: showHidden)
            let restoreSearch = evicted || searchNeedsRefresh
            if needsObservation || evicted { observeLocation() }
            else if directoryNeedsRefresh, !isSearch || searchStopped { reload() }
            if restoreSearch, isSearch, !searchStopped, !searching {
                beginSearch(keepResults: true)
            }
            if evicted {
                // Restore the offset after the first usable rows reach the view.
                restoreScroll = true
                evicted = false
            }
        } else {
            outline.suspend()
            let refreshPending = refreshTimer != nil
            if loading || refreshPending { directoryNeedsRefresh = true }
            refreshTimer?.cancel()
            refreshTimer = nil
            stopListing()
            let restoreSearch = searching || searchNeedsRefresh || (refreshPending && isSearch && !searchStopped)
            scheduledSearch?.cancel()
            if searching { stopSearch(markStopped: false) }
            searchNeedsRefresh = restoreSearch
            folderSizeUpdate?.cancel()
            folderSizeUpdate = nil
        }
    }

    func evictListing() {
        guard !observing else { return }
        outline.reset()
        evicted = true
        watchers = []
        directoryRows = []
        searchRows = []
        remoteRows = []
        remoteRefreshTimes = [:]
        clearPresentation()
    }

    func refreshVolumes() {
        guard observing else { needsObservation = true; return }
        observeLocation()
        refreshSearch()
    }

    private func observeLocation() {
        needsObservation = false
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
            let root = url.resolvingSymlinksInPath().path
            let rootDepth = (root as NSString).pathComponents.count
            return DirectoryEvents(path: root, events: { [weak self] paths in
                Task { @MainActor in
                    guard let self else { return }
                    let folderSizes = Library.shared.settings.cachesFolderSizes == true
                    if folderSizes, self.observing { FolderSizeCache.shared.invalidate(in: url) }
                    let affectsListing = paths?.contains {
                        ($0 as NSString).pathComponents.count <= rootDepth + 1
                    } ?? true
                    guard affectsListing || self.isSearch || folderSizes else { return }
                    self.scheduleRefresh()
                }
            })
        }
    }

    func scheduleRefresh() {
        guard observing else {
            directoryNeedsRefresh = true
            if isSearch && !searchStopped { searchNeedsRefresh = true }
            return
        }
        refreshTimer?.cancel()
        refreshTimer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            self.refreshTimer = nil
            self.refreshContents()
        }
    }

    func refreshContents() {
        guard observing else { return }
        outline.refresh(showHidden: showHidden)
        if isSearch && !searchStopped { directoryNeedsRefresh = true }
        else { reload() }
        refreshSearch()
    }

    private func refreshSearch() {
        guard isSearch, !searchStopped, directory != nil else { return }
        if searching { searchNeedsRefresh = true }
        else { beginSearch(keepResults: true) }
    }

    func setHidden(_ value: Bool) {
        guard showHidden != value else { return }
        showHidden = value
        guard observing else { directoryNeedsRefresh = true; return }
        outline.refresh(showHidden: value)
        stopListing()
        reload()
        if isSearch { beginSearch() }
    }

    private func stopListing() {
        directoryRead?.cancel()
        directoryRead = nil
        readingDirectory = nil
        reloadAgain = false
        publishingListing = false
        recentFilesQuery?.cancel()
        recentFilesQuery = nil
        recentFilesRead?.cancel()
        recentFilesRead = nil
        listing += 1
        loading = false
    }

    func reload() {
        guard observing else { return }
        let networkVolume = location?.volume?.smbURL != nil ? location?.volume : nil
        let target = directory ?? (networkVolume == nil ? nil : location?.availableURL)
        if let target, target == readingDirectory {
            reloadAgain = true
            return
        }
        stopListing()
        directoryNeedsRefresh = false
        if remoteLocation != nil {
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
        guard let directory = target else {
            invalidateSearchResults()
            if let location { message = "「\(location.name)」离线 · \(location.url.path)" }
            directoryRows = []
            clearPresentation()
            return
        }

        let cancel = CancellationFlag()
        let showHidden = showHidden
        directoryRead = cancel
        readingDirectory = directory
        loading = true
        directoryWorker.async { [weak self] in
            let result = Result {
                try DirectoryReader.entries(in: directory, showHidden: showHidden, cancel: cancel, includeDetailMetadata: false)
            }
            guard !cancel.isCancelled else { return }
            Task { @MainActor in
                guard let self, self.listing == version else { return }
                let again = self.reloadAgain
                self.readingDirectory = nil
                self.directoryRead = nil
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
                if !self.isSearch || self.directory == nil {
                    self.publishingListing = true
                    self.updateRows()
                } else {
                    self.loading = false
                }
                if again { self.refreshContents() }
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
            directoryRows = []
            clearPresentation()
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
        guard sortsByRecentAccess != useRecentAccess || self.sort != sort || self.ascending != ascending || sortColumn != nil else { return }
        if isRecentFiles {
            recentFilesOrder = useRecentAccess ? nil : Order(sort: sort, ascending: ascending)
        } else {
            folderOrder = Order(sort: sort, ascending: ascending)
        }
        updateRows()
    }

    func setSort(column: DetailColumn, ascending: Bool) {
        guard column != .check else { return }
        if let sort = column.directorySort {
            setSort(sort, ascending: ascending)
        } else if sortColumn != column || self.ascending != ascending {
            let order = Order(ascending: ascending, column: column)
            if isRecentFiles { recentFilesOrder = order }
            else { folderOrder = order }
            updateRows()
        }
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
            if directoryNeedsRefresh { reload() }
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
            if directoryNeedsRefresh { reload() }
        }
    }

    func stopSearch(markStopped: Bool = true) {
        if markStopped, isSearch {
            searchRows = rows
            rowRequestRevision += 1
            pendingRows = nil
        }
        searchGeneration += 1
        searchFlag?.cancel()
        searchFlag = nil
        searchNeedsRefresh = false
        completingSearch = false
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
        case results([FileEntry], skipped: Int, finished: Bool)
        case error(String)
    }

    private func beginSearch(keepResults: Bool = false) {
        guard observing, isSearch, let directory else { searching = false; return }
        stopSearch(markStopped: false)
        let version = searchGeneration
        let cancel = CancellationFlag()
        let query = query
        let criteria = advancedSearch
        let showHidden = showHidden
        searchFlag = cancel
        searching = true
        if !keepResults { searchRows = []; skipped = 0; updateRows() }
        // Every event contains the cumulative matches, so an obsolete preview can be dropped.
        let (events, continuation) = AsyncStream<SearchEvent>.makeStream(bufferingPolicy: .bufferingNewest(1))
        DispatchQueue.global(qos: .userInitiated).async {
            defer { continuation.finish() }
            var received: [FileEntry] = []
            var nextPreview = 128
            var lastPreview = ContinuousClock.now - .seconds(1)
            let report: ([FileEntry], Int) -> Void = { batch, skipped in
                received.append(contentsOf: batch)
                guard !keepResults, received.count >= nextPreview, lastPreview.duration(to: .now) >= .milliseconds(350) else { return }
                continuation.yield(.results(received, skipped: skipped, finished: false))
                nextPreview = received.count * 4
                lastPreview = .now
            }
            do {
                let skipped: Int
                if let criteria {
                    skipped = try DirectoryReader.search(in: directory, criteria: criteria, showHidden: showHidden,
                                                         cancel: cancel, includeDetailMetadata: false, onBatch: report)
                } else {
                    skipped = try DirectoryReader.search(in: directory, query: query, showHidden: showHidden,
                                                         cancel: cancel, includeDetailMetadata: false, onBatch: report)
                }
                continuation.yield(.results(received, skipped: skipped, finished: true))
            } catch is CancellationError {
                return
            } catch {
                continuation.yield(.error(error.localizedDescription))
            }
        }
        Task { [weak self] in
            for await event in events {
                guard let self, self.searchGeneration == version else { return }
                switch event {
                case .results(let entries, let count, let finished):
                    self.searchRows = entries
                    self.skipped = count
                    if finished { self.listingRevision += 1 }
                    self.completingSearch = finished
                    self.updateRows(keepSelection: !finished)
                case .error(let description):
                    self.message = description
                    self.searching = false
                }
            }
        }
    }

    private func updateRows(keepSelection: Bool = false, changedBranch: String? = nil) {
        rowRequestRevision += 1
        let tree = showsFileTree
        let order = RowOrder(sort: sortsByRecentAccess ? nil : sort, column: sortColumn, ascending: ascending,
                             folderSizes: sort == .size && Library.shared.settings.cachesFolderSizes == true
                                 ? FolderSizeCache.shared.cachedSizes : [:])
        let treeUpdate = !preparingRows && pendingRows == nil
            ? changedBranch.map { TreeUpdate(parent: $0, fromRevision: rowsRevision) } : nil
        let request = RowRequest(
            revision: rowRequestRevision, source: isSearch ? searchRows : directoryRows,
            filter: scope == .current ? query : "", order: order, grouping: grouping,
            keepSelection: keepSelection, expandedDirectories: tree ? outline.listings : nil,
            cachedVersions: tree ? outline.cachedVersions : [], rootRevision: directoryRowsRevision,
            treeCache: presentation.treeSort, treeUpdate: treeUpdate
        )
        if request.order.column == nil, request.source.count < 512,
           (request.expandedDirectories?.values.reduce(0) { $0 + $1.entries.count } ?? 0) < 512 {
            pendingRows = nil
            applyRows(request.prepare(), for: request)
        } else {
            pendingRows = request
            preparePendingRows()
        }
    }

    private func preparePendingRows() {
        guard !preparingRows, let request = pendingRows else { return }
        pendingRows = nil
        preparingRows = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = autoreleasepool { request.prepare() }
            Task { @MainActor in
                guard let self else { return }
                self.preparingRows = false
                if self.rowRequestRevision == request.revision { self.applyRows(result, for: request) }
                self.preparePendingRows()
            }
        }
    }

    private func clearPresentation() {
        rowRequestRevision += 1
        pendingRows = nil
        presentation = RowPresentation()
        rowsRevision += 1
    }

    private func applyRows(_ result: RowPresentation, for request: RowRequest) {
        presentation = result
        rowsRevision += 1
        if !request.keepSelection { selection = selection.filter { result.indexes[$0] != nil } }
        applyPendingSelection()
        if publishingListing {
            publishingListing = false
            loading = false
        }
        if restoreScroll, !result.rows.isEmpty {
            restoreScroll = false
            scrollRequest += 1
        }
        if completingSearch {
            completingSearch = false
            searching = false
            if searchNeedsRefresh { beginSearch(keepResults: true) }
        }
    }

    private func applyPendingSelection() {
        let arrived = pendingSelection.filter { presentation.indexes[$0] != nil }
        if !arrived.isEmpty {
            selection.formUnion(arrived)
            pendingSelection.subtract(arrived)
            revealSelection += 1
        }
    }

    func folderSizeDidChange() {
        guard sort == .size, observing, folderSizeUpdate == nil else { return }
        folderSizeUpdate = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) }
            catch { return }
            guard let self else { return }
            self.folderSizeUpdate = nil
            self.updateRows(keepSelection: true)
        }
    }

    func select(_ url: URL) {
        select(paths: [url.path])
    }

    func setTreeExpanded(_ entry: FileEntry, expanded: Bool) {
        guard observing, showsFileTree, entry.browsable, presentation.indexes[entry.id] != nil else { return }
        outline.setExpanded(entry.url, expanded: expanded, showHidden: showHidden, reportError: true)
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
        applyPendingSelection()
    }
}
