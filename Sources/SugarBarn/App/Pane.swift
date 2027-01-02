import AppKit
import FileCore
import Observation

enum SearchScope: String, CaseIterable, Identifiable {
    case recursive = "搜索此文件夹及子文件夹", current = "筛选本层"
    var id: Self { self }
}

enum PaneViewMode: String, CaseIterable, Identifiable, Codable {
    case dualBrowse = "双窗浏览", directoryTree = "fileTree", details = "详情列表", icons = "图标视图", columns = "分栏视图"
    static let allCases: [Self] = [.dualBrowse, .details, .directoryTree, .columns]
    var id: Self { self }
    var title: String {
        switch self {
        case .dualBrowse: "目录浏览"
        case .directoryTree: "目录树"
        case .details: "列表"
        case .columns: "分栏"
        case .icons: "图标"
        }
    }

    var supportsListLayout: Bool { self == .dualBrowse || self == .details }

    var commandKey: String {
        switch self {
        case .dualBrowse: "dualBrowse"
        case .details: "list"
        case .directoryTree: "directoryTree"
        case .columns: "columns"
        case .icons: "icons"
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

enum FileListLayout: String, Codable, CaseIterable, Identifiable {
    case details, list, icons, thumbnails, slideshow
    var id: Self { self }
    var title: String {
        switch self {
        case .details: "详情"
        case .list: "列表"
        case .icons: "图标"
        case .thumbnails: "缩略图"
        case .slideshow: "幻灯片"
        }
    }
    var commandKey: String {
        switch self {
        case .details: "detailLayout"
        case .list: "compactList"
        default: rawValue
        }
    }
    var usesGrid: Bool { self == .list || self == .icons || self == .thumbnails }
}

enum ThumbnailScale: Int, Codable, CaseIterable {
    case one = 1, two = 2, four = 4, six = 6
    var side: CGFloat { CGFloat(rawValue) * 50 }
}

struct FileSurfaceLayout: Hashable {
    let window: PaneViewMode
    let list: FileListLayout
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
    private(set) var directory: URL? {
        didSet {
            if hasDirectory != (directory != nil) { hasDirectory = directory != nil }
        }
    }
    private(set) var hasDirectory = false
    private(set) var presentation = RowPresentation() {
        didSet {
            if rowCount != rows.count { rowCount = rows.count }
            if hasRows != !rows.isEmpty { hasRows = !rows.isEmpty }
            if !selection.isEmpty { updateSelectedEntries() }
        }
    }
    var rows: [FileEntry] { presentation.rows }
    private(set) var rowCount = 0
    private(set) var hasRows = false
    private(set) var rowsRevision = 0

    struct ContentVersion: Hashable {
        let modified: Date?
        let size: Int
        let revision: Int
    }

    func contentVersion(for entry: FileEntry) -> ContentVersion {
        ContentVersion(modified: entry.modified, size: entry.size, revision: fileContentRevisions[entry.id, default: 0])
    }

    struct RowPresentation: Sendable {
        var rows: [FileEntry] = []
        var indexes: [String: Int] = [:]
        var treeRows: [String: TreeRow]? = nil
        var treeUpdate: TreeUpdate?
        var rowDifference: RowDifference?
        fileprivate var contentChanged = true
        fileprivate var treeSort: TreeSortCache?
    }

    struct RowDifference: Sendable {
        let fromRevision: Int
        let removed: IndexSet
        let inserted: IndexSet
        let updated: IndexSet

        static func between(_ old: RowPresentation, _ new: RowPresentation, changed: Set<String>,
                            from revision: Int, orderChanged: Bool) -> Self? {
            guard !old.rows.isEmpty, old.indexes.count == old.rows.count, new.indexes.count == new.rows.count else { return nil }
            var removed = IndexSet()
            var inserted = IndexSet()
            var updated = IndexSet()
            for (index, entry) in old.rows.enumerated() where new.indexes[entry.id] == nil { removed.insert(index) }
            for (index, entry) in new.rows.enumerated() {
                if let previous = old.indexes[entry.id] {
                    if old.rows[previous] != entry || changed.contains(entry.id) {
                        if orderChanged && previous != index {
                            removed.insert(previous)
                            inserted.insert(index)
                        } else {
                            updated.insert(index)
                        }
                    }
                } else {
                    inserted.insert(index)
                }
            }
            let count = removed.count + inserted.count + updated.count
            guard count == 1 || (count <= 200 && count * 10 <= old.rows.count),
                  old.rows.count - removed.count + inserted.count == new.rows.count else { return nil }
            let survivingOld = old.rows.enumerated().lazy.filter { !removed.contains($0.offset) }.map { $0.element.id }
            let survivingNew = new.rows.enumerated().lazy.filter { !inserted.contains($0.offset) }.map { $0.element.id }
            guard survivingOld.elementsEqual(survivingNew) else { return nil }
            return Self(fromRevision: revision, removed: removed, inserted: inserted, updated: updated)
        }
    }

    struct TreeUpdate: Sendable {
        let parent: String
        let fromRevision: Int
    }

    struct TreeRow: Equatable, Sendable {
        let depth: Int
        let expanded: Bool
    }

    fileprivate struct RowOrder: Hashable, Sendable {
        let sort: DirectorySort?
        let column: DetailColumn?
        let ascending: Bool
        let folderSizes: [String: Int64]

        func apply(to entries: [FileEntry], cancel: CancellationFlag) -> [FileEntry] {
            if let column { return FileDetailMetadata.order(entries, by: column, ascending: ascending, cancel: cancel) }
            return sort?.order(entries, ascending: ascending, folderSizes: folderSizes, foldersFirst: true) ?? entries
        }
    }

    fileprivate struct TreeSortCache: Sendable {
        let order: RowOrder
        let rootRevision: Int
        let branchVersions: [String: UUID]
        let root: [FileEntry]
        var branches: [UUID: [FileEntry]]
    }

    private struct RowConfiguration: Hashable, Sendable {
        let revision: Int
        let search: Bool
        let filter: String
        let order: RowOrder
        let grouping: FileGrouping
        let treeRevision: Int?
        let attributeRevision: Int

        func matchesRows(as other: Self) -> Bool {
            search == other.search && filter == other.filter && order == other.order
                && grouping == other.grouping && treeRevision == other.treeRevision
                && attributeRevision == other.attributeRevision
        }

        func withRevision(_ revision: Int) -> Self {
            Self(revision: revision, search: search, filter: filter, order: order,
                 grouping: grouping, treeRevision: treeRevision, attributeRevision: attributeRevision)
        }
    }

    private struct RowRequest: Sendable {
        let revision: Int
        let source: [FileEntry]
        let filter: String
        let order: RowOrder
        let grouping: FileGrouping
        let keepSelection: Bool
        let applyPending: Bool
        let expandedDirectories: [String: DirectoryOutline.Listing]?
        let cachedVersions: Set<UUID>
        let rootRevision: Int
        let treeCache: TreeSortCache?
        let treeUpdate: TreeUpdate?
        let configuration: RowConfiguration
        let previousConfiguration: RowConfiguration?
        let previous: RowPresentation
        let baseRevision: Int
        let changedPaths: Set<String>
        let cachedRows: [FileEntry]?
        let cancel = CancellationFlag()

        func prepare() -> RowPresentation {
            let stage = DirectoryMetrics.begin("Prepare Rows", count: source.count)
            defer { DirectoryMetrics.end("Prepare Rows", stage) }
            let matching = filter.isEmpty ? source : source.filter { DirectoryReader.matches($0.name, query: filter) }
            if let expandedDirectories {
                let priorSort = treeCache?.order == order ? treeCache : nil
                let root = priorSort.flatMap { $0.rootRevision == rootRevision ? $0.root : nil } ?? order.apply(to: matching, cancel: cancel)
                var sorted = priorSort?.branches.filter { cachedVersions.contains($0.key) } ?? [:]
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
                            let entries = sorted[children.version] ?? order.apply(to: children.entries, cancel: cancel)
                            sorted[children.version] = entries
                            append(entries, depth: depth + 1)
                        }
                    }
                }
                let versions = expandedDirectories.mapValues(\.version)
                var appliedUpdate: TreeUpdate?
                if let update = treeUpdate, let base = previous.treeSort, base.order == order, base.rootRevision == rootRevision,
                   let index = previous.indexes[update.parent], let parent = previous.treeRows?[update.parent],
                   let oldStates = previous.treeRows {
                    let components = (update.parent as NSString).pathComponents
                    let unaffected = { (key: String) in !(key as NSString).pathComponents.starts(with: components) }
                    if versions.filter({ unaffected($0.key) }) == base.branchVersions.filter({ unaffected($0.key) }) {
                        var end = index + 1
                        while end < previous.rows.count, (oldStates[previous.rows[end].id]?.depth ?? 0) > parent.depth { end += 1 }
                        let removed = previous.rows[(index + 1)..<end]
                        let removedIDs = Set(removed.map(\.id))
                        treeRows = oldStates.filter { !removedIDs.contains($0.key) }
                        indexes = previous.indexes.filter { !removedIDs.contains($0.key) }
                        let entry = previous.rows[index]
                        treeRows[entry.id] = TreeRow(depth: parent.depth, expanded: expandedDirectories[entry.id] != nil)
                        if let children = expandedDirectories[entry.id] {
                            let entries = sorted[children.version] ?? order.apply(to: children.entries, cancel: cancel)
                            sorted[children.version] = entries
                            append(entries, depth: parent.depth + 1)
                        }
                        rows = Array(previous.rows[...index]) + rows + Array(previous.rows[end...])
                        for offset in (index + 1)..<rows.count { indexes[rows[offset].id] = offset }
                        appliedUpdate = update
                    }
                }
                if appliedUpdate == nil { append(root, depth: 0) }
                return RowPresentation(rows: rows, indexes: indexes, treeRows: treeRows, treeUpdate: appliedUpdate,
                                       contentChanged: previous.rows != rows || previous.treeRows != treeRows, treeSort: TreeSortCache(order: order, rootRevision: rootRevision, branchVersions: versions,
                                                               root: root, branches: sorted))
            }
            let sortedRows: [FileEntry]
            if let cachedRows {
                sortedRows = cachedRows
            } else {
                var orderedRows = ordered(matching)
                if grouping == .type {
                    let folders = orderedRows.filter(\.browsable)
                    let groups = Dictionary(grouping: orderedRows.filter { !$0.browsable }, by: \.type)
                    let types = groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                    orderedRows = folders + types.flatMap { groups[$0] ?? [] }
                }
                sortedRows = orderedRows
            }
            let indexes = Dictionary(sortedRows.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
            var result = RowPresentation(rows: sortedRows, indexes: indexes, contentChanged: previous.rows != sortedRows || previous.treeRows != nil)
            if grouping == .none, previousConfiguration?.grouping == FileGrouping.none, previous.treeRows == nil {
                result.rowDifference = RowDifference.between(previous, result, changed: changedPaths,
                                                            from: baseRevision, orderChanged: true)
            }
            return result
        }

        private func ordered(_ matching: [FileEntry]) -> [FileEntry] {
            guard let sort = order.sort, order.column == nil, grouping == .none, filter.isEmpty,
                  let previousConfiguration, previousConfiguration.order == order,
                  previousConfiguration.grouping == grouping, previousConfiguration.filter == filter,
                  !previousConfiguration.search, !configuration.search, previous.treeRows == nil,
                  !changedPaths.isEmpty, changedPaths.count <= 200,
                  changedPaths.count <= max(1, previous.rows.count / 10),
                  previousConfiguration.revision + 1 == configuration.revision else {
                return order.apply(to: matching, cancel: cancel)
            }
            let retained = previous.rows.filter { !changedPaths.contains($0.id) }
            let additions = matching.filter { changedPaths.contains($0.id) }
            guard retained.count + additions.count == matching.count else {
                return order.apply(to: matching, cancel: cancel)
            }
            let ordered = order.apply(to: additions, cancel: cancel)
            var left = 0
            var right = 0
            var merged: [FileEntry] = []
            merged.reserveCapacity(matching.count)
            while left < retained.count, right < ordered.count {
                if sort.precedes(ordered[right], retained[left], ascending: order.ascending,
                                 folderSizes: order.folderSizes, foldersFirst: true) {
                    merged.append(ordered[right])
                    right += 1
                } else {
                    merged.append(retained[left])
                    left += 1
                }
            }
            merged += retained[left...]
            merged += ordered[right...]
            return merged
        }
    }

    // Share one bounded set of sorted rows and indexes across panes and tabs.
    private static var renderedListings: [RenderedListingCache] = []
    private static let maxRenderedRows = 20_000
    private static let maxRenderedListings = 32

    private struct CompleteListing: Sendable {
        let url: URL
        let hidden: Bool
        let identity: FileIdentity
        // Local patches change the row version. The original store version still owns
        // eviction and the watcher, but cannot prove these rows are up to date.
        let storeVersion: UUID
        var version: UUID

        init(_ url: URL, hidden: Bool, snapshot: DirectorySnapshot) {
            self.url = url
            self.hidden = hidden
            identity = snapshot.identity
            storeVersion = snapshot.version
            version = snapshot.version
        }
    }

    private struct RenderedListingCache: Sendable {
        let listing: CompleteListing
        let entries: [FileEntry]
        let presentation: RowPresentation
        let configuration: RowConfiguration
        let saved: ContinuousClock.Instant
    }

    var selection: Set<String> = [] {
        didSet {
            if selectionCount != selection.count { selectionCount = selection.count }
            updateSelectedEntries()
        }
    }
    private(set) var selectionCount = 0
    private(set) var selected: [FileEntry] = []
    var viewMode: PaneViewMode = .dualBrowse {
        didSet {
            guard oldValue != viewMode else { return }
            if viewMode != .directoryTree { outline.reset() }
            updateRows()
        }
    }
    var listLayout: FileListLayout = .details
    var thumbnailScale: ThumbnailScale = .two
    var canChooseListLayout: Bool { remoteLocation == nil && viewMode.supportsListLayout }
    var effectiveListLayout: FileListLayout {
        if viewMode == .icons { return .icons }
        return canChooseListLayout ? listLayout : .details
    }
    var surfaceLayout: FileSurfaceLayout { .init(window: viewMode, list: effectiveListLayout) }
    var dualBrowseRoot: URL? {
        guard let directory, remoteLocation == nil, !filtersCurrentItemsOnly else { return nil }
        if let root = currentHistoryLocation.browseRoot?.availableURL,
           Self.isWithin(directory, root: root) { return root }
        return directory
    }
    var showsDualBrowse: Bool {
        viewMode == .dualBrowse && hasDirectory && remoteLocation == nil && !filtersCurrentItemsOnly
    }
    var directoryTreeOrder = DirectoryTreeOrder()
    var showsFileTree: Bool { viewMode == .directoryTree && directory != nil && remoteLocation == nil && !showsSource && !hasSearch }
    private struct Order {
        var sort = DirectorySort.name
        var ascending = true
        var column: DetailColumn?
    }
    private var folderOrder = Order()
    private var recentFilesOrder: Order?
    private var usesGlobalSort = true
    var sort: DirectorySort {
        if !isRecentFiles { return usesGlobalSort ? (Library.shared.settings.fileSort ?? folderOrder.sort) : folderOrder.sort }
        return recentFilesOrder?.sort ?? .name
    }
    var ascending: Bool {
        if !isRecentFiles { return usesGlobalSort ? (Library.shared.settings.fileSortAscending ?? folderOrder.ascending) : folderOrder.ascending }
        return recentFilesOrder?.ascending ?? true
    }
    var sortColumn: DetailColumn? {
        if !isRecentFiles { return usesGlobalSort ? (Library.shared.settings.fileSortColumn ?? folderOrder.column) : folderOrder.column }
        return recentFilesOrder?.column
    }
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
    @ObservationIgnored var offsets: [FileSurfaceLayout: CGPoint] = [:]
    @ObservationIgnored var browseTreeExpansion: (root: String, paths: Set<String>)?
    @ObservationIgnored private var rowRequestRevision = 0
    @ObservationIgnored private var preparingRows = false
    @ObservationIgnored private var pendingRows: RowRequest?
    @ObservationIgnored private var currentRows: RowRequest?
    @ObservationIgnored private var rowConfiguration: RowConfiguration?
    @ObservationIgnored private var attributeGeneration = 0
    @ObservationIgnored private var searchRowsRevision = 0
    @ObservationIgnored private lazy var outline: DirectoryOutline = {
        let outline = DirectoryOutline()
        outline.didChange = { [weak self] path in self?.updateRows(changedBranch: path) }
        return outline
    }()
    @ObservationIgnored private let directoryWorker = DispatchQueue(label: "com.sugarbarn.directory-read", qos: .userInitiated)
    @ObservationIgnored private var directoryRead: Task<Void, Never>?
    @ObservationIgnored private var watcherSetup: Task<Void, Never>?
    @ObservationIgnored private var watcherGeneration = 0
    @ObservationIgnored private var watcherRetry: Task<Void, Never>?
    @ObservationIgnored private var readingDirectory: URL?
    @ObservationIgnored private var readChanges = false
    @ObservationIgnored private var readingLibrary = false
    @ObservationIgnored private var libraryListings: [String: [FileEntry]] = [:]
    @ObservationIgnored private var libraryErrors: [String: String] = [:]
    @ObservationIgnored private var eventRoots: [DirectoryEventRoot] = []
    @ObservationIgnored private var changeSubscription: DirectoryChanges.Subscription?
    @ObservationIgnored private lazy var refreshSchedule = DirectoryRefreshSchedule(
        ready: { [weak self] in
            guard let self else { return false }
            return self.watcherSetup == nil && self.readingDirectory == nil && !self.readChanges &&
                !self.readingLibrary && self.recentFilesQuery == nil && self.recentFilesRead == nil
        },
        perform: { [weak self] change in self?.applyDirectoryChange(change) }
    )
    private(set) var fileContentRevisions: [String: Int] = [:]
    private(set) var fileAttributeRevisions: [String: Int] = [:]
    @ObservationIgnored private var observedAttributes: Set<String> = []
    @ObservationIgnored private var fileRevisionCounter = 0
    @ObservationIgnored private var knownFileIdentities: [String: FileIdentity] = [:]
    @ObservationIgnored private var publishingListing = false
    @ObservationIgnored private var completeListing: CompleteListing?
    @ObservationIgnored private var cachedListingPreview: (listing: Int, url: URL, entries: [FileEntry])?
    @ObservationIgnored private var directoryNeedsRefresh = false
    @ObservationIgnored private var sortObserver: NSObjectProtocol?
    @ObservationIgnored private var searchNeedsRefresh = false
    @ObservationIgnored private var completingSearch = false
    @ObservationIgnored private(set) var observing = true
    @ObservationIgnored private var evicted = false
    @ObservationIgnored private var needsObservation = true
    @ObservationIgnored private var restoreScroll = false
    @ObservationIgnored private var directoryRowsRevision = 0
    @ObservationIgnored private var directoryRows: [FileEntry] = [] {
        didSet { directoryRowsRevision += 1 }
    }
    @ObservationIgnored private var searchRows: [FileEntry] = [] { didSet { searchRowsRevision += 1 } }
    @ObservationIgnored private var ordinarySelection: Set<String>?
    @ObservationIgnored private var savedOffsets: [FileSurfaceLayout: CGPoint]?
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
    @ObservationIgnored private var watchers: [DirectoryChanges.Subscription] = []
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
        sortObserver = NotificationCenter.default.addObserver(forName: .sugarBarnFileSortChanged, object: nil, queue: .main) {
            [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isRecentFiles else { return }
                self.usesGlobalSort = true
                if self.observing { self.updateRows() }
            }
        }
        if observing { observeLocation() }
        else {
            directory = location?.availableURL
            hasDirectory = directory != nil
        }
    }

    deinit {
        if let sortObserver { NotificationCenter.default.removeObserver(sortObserver) }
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
    // Commands observe just the ordered entries they act on. Replacing the row
    // indexes for an unrelated file must not invalidate every menu and button.
    private func updateSelectedEntries() {
        guard !selection.isEmpty else {
            if !selected.isEmpty { selected = [] }
            return
        }
        let visible = rows
        let indexes = presentation.indexes
        let ids = selection
        let entries = ids.count > visible.count / 4 && indexes.count == visible.count
            ? visible.filter { ids.contains($0.id) }
            : ids.compactMap { indexes[$0] }.sorted().map { visible[$0] }
        if entries != selected { selected = entries }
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

    @discardableResult
    func followRenamedFolders(_ moves: [(key: URL, value: URL)]) -> Bool {
        func movedURL(_ url: URL, isDirectory: Bool) -> URL? {
            let components = url.pathComponents
            guard let (old, new) = moves.first(where: { components.starts(with: $0.key.pathComponents) }) else { return nil }
            let suffix = components.dropFirst(old.pathComponents.count)
            guard !suffix.isEmpty else { return URL(fileURLWithPath: new.path, isDirectory: isDirectory) }
            return new.appendingPathComponent(suffix.joined(separator: "/"), isDirectory: isDirectory)
        }

        func relocated(_ reference: LocationReference?) -> LocationReference? {
            guard let reference else { return nil }
            let path = reference.volume?.root.path == "/" ? reference.url : reference.availableURL ?? reference.url
            guard let url = movedURL(path, isDirectory: true) else { return reference }
            return LocationReference(url)
        }

        func relocatedSelection(_ paths: Set<String>) -> Set<String> {
            Set(paths.map { path in
                movedURL(URL(fileURLWithPath: path, isDirectory: false), isDirectory: false)?.path ?? path
            })
        }

        let previous = currentHistoryLocation
        let updated = history.map { item in
            var item = item
            item.location = relocated(item.location)
            item.browseRoot = relocated(item.browseRoot)
            return item
        }
        guard updated != history else { return false }
        history = updated
        if currentHistoryLocation != previous {
            if let ordinarySelection { self.ordinarySelection = relocatedSelection(ordinarySelection) }
            show(currentHistoryLocation, selecting: relocatedSelection(selection.union(pendingSelection)), preservingSearch: hasSearch)
        }
        return true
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

    private func show(_ location: HistoryLocation, selecting: Set<String>, preservingSearch: Bool = false) {
        DirectoryMetrics.event("Navigate")
        rememberRenderedListing()
        outline.reset()
        if isRecentFiles != location.recentFiles { isRecentFiles = location.recentFiles }
        if resourceLibraryID != location.resourceLibraryID { resourceLibraryID = location.resourceLibraryID }
        if remoteLocation != location.remote { remoteLocation = location.remote }
        if !remoteRows.isEmpty { remoteRows = [] }
        if !remoteSelection.isEmpty { remoteSelection = [] }
        self.location = location.location
        if !missingLibraryMembers.isEmpty { missingLibraryMembers = [] }
        refreshSchedule.cancel()
        fileContentRevisions = [:]
        fileAttributeRevisions = [:]
        knownFileIdentities = [:]
        observedAttributes = []
        libraryListings = [:]
        libraryErrors = [:]
        stopSearch(markStopped: preservingSearch && searchStopped)
        scheduledSearch?.cancel()
        if !preservingSearch {
            ordinarySelection = nil
            savedOffsets = nil
            if !filter.isEmpty { filter = "" }
            if advancedSearch != nil { advancedSearch = nil }
            if smartFolderID != nil { smartFolderID = nil }
        }
        offsets = [:]
        restoreScroll = false
        scrollRequest += 1
        skipped = 0
        message = nil
        completeListing = nil
        cachedListingPreview = nil
        searchRows = []
        if !selection.isEmpty { selection = [] }
        if !preservingSearch, let cached = renderedListing(for: location) {
            cancelRowPreparation()
            restoreRenderedListing(cached)
        } else {
            directoryRows = []
            clearPresentation()
        }
        pendingSelection = selecting
        stopListing()
        watchers = []
        watcherRetry?.cancel()
        watcherSetup?.cancel()
        watcherSetup = nil
        eventRoots = []
        changeSubscription = nil
        needsObservation = true
        if observing {
            observeLocation()
            if preservingSearch { refreshSearch() }
        } else {
            directory = self.location?.availableURL
            searchNeedsRefresh = preservingSearch && isSearch && !searchStopped
        }
    }

    func setObserving(_ value: Bool) {
        guard observing != value else { return }
        observing = value
        if value {
            outline.refresh(showHidden: showHidden)
            updateRows(keepSelection: true)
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
            // A pending request is for the visible editor only. An active edit
            // already belongs to the coordinator that started it.
            renameItem = nil
            outline.suspend()
            let refreshPending = refreshSchedule.hasPending
            directoryNeedsRefresh = true
            needsObservation = true
            refreshSchedule.cancel()
            currentRows?.cancel.cancel()
            pendingRows = nil
            watchers = []
            watcherRetry?.cancel()
            watcherSetup?.cancel()
            watcherSetup = nil
            eventRoots = []
            changeSubscription = nil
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
        watcherRetry?.cancel()
        watcherSetup?.cancel()
        watcherSetup = nil
        eventRoots = []
        completeListing = nil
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
        stopListing()
        watcherGeneration += 1
        watchers = []
        watcherRetry?.cancel()
        watcherSetup?.cancel()
        watcherSetup = nil
        eventRoots = []
        if resourceLibraryID != nil { location = resourceLibrary?.destination }
        var resolvedIdentity: FileIdentity?
        directory = location?.availableURL.flatMap { url in
            if location?.volume?.smbURL != nil { return url }
            do {
                let identity = try FileIdentity(url, follow: true)
                guard identity.directory else { return nil }
                resolvedIdentity = identity
                return url
            } catch let error as NSError
                where error.domain == NSPOSIXErrorDomain && [Int(ENOENT), Int(ENOTDIR)].contains(error.code) {
                return nil
            } catch {
                return url
            }
        }
        if let previous = completeListing,
           directory?.path != previous.url.path || resolvedIdentity.map({ !$0.sameObject(as: previous.identity) }) == true {
            invalidateSearchResults()
            discardDirectoryRows()
        }
        let watched = resourceLibrary?.members.compactMap(\.availableURL) ?? [directory].compactMap { $0 }
        if watched.isEmpty {
            configureObservers([], attempted: 0)
        } else {
            if !loading { loading = true }
            // Resolve paths while the main actor updates the window. Register
            // observers before reading so a change during the read is not lost.
            let resolving = Task.detached(priority: .userInitiated) {
                watched.compactMap { DirectoryEventRoot($0) }
            }
            watcherSetup = Task { [weak self] in
                let roots = await resolving.value
                guard !Task.isCancelled, let self, self.observing else { return }
                self.configureObservers(roots, attempted: watched.count)
            }
        }
    }

    private func configureObservers(_ roots: [DirectoryEventRoot], attempted: Int) {
        watcherSetup = nil
        eventRoots = roots
        let generation = watcherGeneration
        watchers = eventRoots.compactMap { root in
            DirectoryListingStore.shared.watching(root) { [weak self] events in
                guard let self, self.observing, self.watcherGeneration == generation else { return }
                let change = DirectoryChange(events: events, root: root)
                if self.showsFileTree { DirectoryDisclosure.invalidate(change) }
                if events.contains(where: \.rootChanged), self.resourceLibraryID == nil {
                    self.observeLocation()
                    self.refreshSearch()
                } else {
                    self.receiveDirectoryChange(change)
                }
            }
        }
        changeSubscription = DirectoryChanges.shared.subscribe { [weak self] change in
            guard let self else { return false }
            self.receiveDirectoryChange(change)
            return true
        }
        reload(force: false)
        refreshSchedule.drain()
        if attempted > watchers.count {
            watcherRetry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, self.observing else { return }
                self.observeLocation()
            }
        }
    }

    private func receiveDirectoryChange(_ change: DirectoryChange) {
        guard observing else { return }
        if let remoteLocation, let connection = remoteMapping?.connectionID,
           change.remoteParentsByConnection[connection]?.contains(remoteLocation.path) == true {
            remoteRevision += 1
            return
        }
        if !change.applications.isEmpty {
            let affected = Set(rows.compactMap { entry in
                entry.contentType.map { change.applications.contains($0.identifier) } == true ? entry.id : nil
            })
            if !affected.isEmpty {
                updateFileVersions(contents: [], attributes: affected)
                if sortColumn == .application { updateRows() }
            }
        }
        let recursive = isSearch || showsFileTree || resourceLibraryID != nil || Library.shared.settings.cachesFolderSizes == true
        var matched = DirectoryChange()
        for root in eventRoots { matched.merge(change.matching(root, recursive: recursive)) }
        if isRecentFiles {
            let visiblePaths = Set(directoryRows.map(\.id))
            for (url, effect) in change.paths {
                if visiblePaths.contains(url.path) { matched.paths[url] = effect }
                if effect.contains(.structure), directoryRows.contains(where: { $0.url.pathComponents.starts(with: url.pathComponents) }) {
                    matched.roots.insert(url)
                }
            }
            for root in change.roots where directoryRows.contains(where: { $0.url.pathComponents.starts(with: root.pathComponents) }) {
                matched.roots.insert(root)
            }
        }
        if !matched.isEmpty {
            DirectoryMetrics.event("Directory Changes Queued", count: matched.paths.count)
            refreshSchedule.submit(matched)
        }
    }

    func refreshContents() {
        guard observing else { return }
        if showsFileTree || showsDualBrowse, let directory {
            // A dual-browse root can be the entire home directory. Refresh the
            // current subtree without re-enumerating unrelated siblings.
            DirectoryDisclosure.invalidate(DirectoryChange(roots: [directory]))
        }
        var change = DirectoryChange()
        change.manual = true
        refreshSchedule.submit(change)
    }

    private func applyDirectoryChange(_ change: DirectoryChange) {
        guard observing, change.manual || !change.paths.isEmpty || !change.roots.isEmpty else { return }
        if change.manual {
            invalidateFileChanges(change)
            restoreRenamedSelection(change.renames)
            if Library.shared.settings.cachesFolderSizes == true {
                FolderSizeCache.shared.invalidate(paths: [], roots: Set(eventRoots.map(\.display)))
            }
            outline.refresh(showHidden: showHidden)
            invalidateVisibleAttributes()
            if eventRoots.isEmpty, location != nil, directory == nil { observeLocation() }
            else { reload() }
            refreshSearch()
            return
        }
        if Library.shared.settings.cachesFolderSizes == true {
            let paths = Set(change.paths.keys)
            let subtreeChanges = Set(change.paths.filter { $0.value.contains(.structure) }.keys)
            FolderSizeCache.shared.invalidate(paths: paths, roots: change.roots.union(subtreeChanges))
        }
        if isSearch && !searchStopped { refreshSearch() }
        if resourceLibraryID != nil {
            invalidateFileChanges(change)
            let parents = Set(change.paths.keys.map { $0.deletingLastPathComponent().path }).union(change.roots.map(\.path))
            reloadLibrary(version: listing, affected: parents, force: false)
            return
        }
        if isRecentFiles { invalidateFileChanges(change); reload(); return }
        guard let directory else { observeLocation(); return }
        let paths = change.paths.filter { $0.key.deletingLastPathComponent().path == directory.path }
        if isSearch || showsFileTree {
            var descendants = DirectoryChange()
            descendants.paths = change.paths.filter { paths[$0.key] == nil }
            invalidateFileChanges(descendants)
        }
        guard !paths.isEmpty || !change.roots.isEmpty else { return }
        guard change.roots.isEmpty, paths.count <= 200,
              let complete = completeListing, complete.url == directory, complete.hidden == showHidden else {
            invalidateFileChanges(change)
            restoreRenamedSelection(change.renames)
            invalidateVisibleAttributes()
            reload()
            return
        }
        let version = listing
        let hidden = showHidden
        let old = directoryRows
        let identities = knownFileIdentities
        readChanges = true
        directoryWorker.async { [weak self] in
            let result = Result {
                try DirectoryEventRoot.verify(directory, matches: complete.identity)
                var revised: [String: FileEntry] = [:]
                var newIdentities: [String: FileIdentity] = [:]
                var contentChanged: Set<String> = []
                var attributesChanged: Set<String> = []
                for (url, effect) in paths {
                    let current = try FileIdentity.existing(url)
                    if let current {
                        if let entry = try DirectoryReader.entry(at: url, showHidden: hidden) {
                            revised[entry.id] = entry
                        }
                        newIdentities[url.path] = current
                    }
                    if effect.contains(.content) { contentChanged.insert(url.path) }
                    if effect.contains(.attributes) || identities[url.path] != current { attributesChanged.insert(url.path) }
                }
                var changedPaths = Set(paths.keys.map(\.path)).union(revised.keys)
                let patch = try DirectoryReader.replacing(old, with: revised, paths: changedPaths, showHidden: hidden)
                changedPaths.formUnion(patch.renamed.keys)
                try DirectoryEventRoot.verify(directory, matches: complete.identity)
                return (patch, patch.entries != old, changedPaths, newIdentities, contentChanged, attributesChanged)
            }
            Task { @MainActor [weak self] in
                guard let self, self.listing == version, self.directory == directory, self.readChanges else { return }
                self.readChanges = false
                switch result {
                case .success(let (patch, changed, changedPaths, identities, contents, attributes)):
                    for path in paths.keys { self.knownFileIdentities[path.path] = identities[path.path] }
                    FileDetailCache.shared.invalidate(paths: attributes.union(contents))
                    self.updateFileVersions(contents: contents, attributes: attributes)
                    if changed || (self.sortColumn != nil && !attributes.isEmpty) {
                        self.discardRenderedListing()
                        // A local patch no longer represents the version in the shared store.
                        self.completeListing?.version = UUID()
                    }
                    var renames = Dictionary(change.renames.map { ($0.key.path, $0.value.path) }, uniquingKeysWith: { _, latest in latest })
                    renames.merge(patch.renamed) { supplied, _ in supplied }
                    self.restoreRenamedSelection(renames)
                    if changed {
                        self.directoryRows = patch.entries
                        self.listingRevision += 1
                    }
                    if changed || (self.sortColumn != nil && !attributes.isEmpty) { self.updateRows(changedPaths: changedPaths) }
                    else { self.applyPendingSelection() }
                case .failure:
                    self.invalidateFileChanges(change)
                    self.restoreRenamedSelection(change.renames)
                    self.reload()
                }
                self.refreshSchedule.drain()
            }
        }
    }

    private func invalidateFileChanges(_ change: DirectoryChange) {
        let paths = Set(change.paths.keys.map(\.path))
        FileDetailCache.shared.invalidate(paths: paths, roots: change.roots)
        updateFileVersions(contents: Set(change.paths.filter { $0.value.contains(.content) }.keys.map(\.path)), attributes: paths)
    }

    private func restoreRenamedSelection(_ renames: [URL: URL]) {
        restoreRenamedSelection(Dictionary(renames.map { ($0.key.path, $0.value.path) }, uniquingKeysWith: { _, latest in latest }))
    }

    private func restoreRenamedSelection(_ renames: [String: String]) {
        guard !renames.isEmpty else { return }
        let selected = selection.union(pendingSelection).intersection(renames.keys)
        guard !selected.isEmpty else { return }
        if !selection.isDisjoint(with: selected) { selection.subtract(selected) }
        if !pendingSelection.isDisjoint(with: selected) { pendingSelection.subtract(selected) }
        for old in selected {
            if let new = renames[old] { pendingSelection.insert(new) }
        }
    }

    private func updateFileVersions(contents: Set<String>, attributes: Set<String>) {
        if !contents.isEmpty || !attributes.isEmpty { CloudStatusCache.shared.invalidate(contents.union(attributes)) }
        if !contents.isEmpty {
            fileRevisionCounter += 1
            for path in contents { fileContentRevisions[path] = fileRevisionCounter }
        }
        if !attributes.isEmpty {
            attributeGeneration += 1
            for path in attributes { fileAttributeRevisions[path] = attributeGeneration }
        }
        if fileContentRevisions.count > 10_000 {
            fileContentRevisions = fileContentRevisions.filter { selection.contains($0.key) || observedAttributes.contains($0.key) }
        }
        if fileAttributeRevisions.count > 10_000 {
            fileAttributeRevisions = fileAttributeRevisions.filter { selection.contains($0.key) || observedAttributes.contains($0.key) }
        }
    }

    func noteVisibleAttributes(_ path: String) {
        if observedAttributes.count >= 512 { observedAttributes = [] }
        observedAttributes.insert(path)
    }

    private func invalidateVisibleAttributes() {
        let paths = observedAttributes.union(selection)
        FileDetailCache.shared.invalidate(paths: paths, roots: Set(eventRoots.map(\.display)))
        updateFileVersions(contents: [], attributes: paths)
        if paths.isEmpty { attributeGeneration += 1 }
    }

    private func refreshSearch() {
        guard isSearch, !searchStopped, directory != nil else { return }
        if searching { searchNeedsRefresh = true }
        else { beginSearch(keepResults: true) }
    }

    func setHidden(_ value: Bool) {
        guard showHidden != value else { return }
        showHidden = value
        completeListing = nil
        rowRequestRevision += 1
        pendingRows = nil
        guard observing else { directoryNeedsRefresh = true; return }
        outline.refresh(showHidden: value)
        stopListing()
        reload()
        if isSearch { beginSearch() }
    }

    private func stopListing(keepLoading: Bool = false) {
        directoryRead?.cancel()
        directoryRead = nil
        readingDirectory = nil
        readChanges = false
        readingLibrary = false
        publishingListing = false
        recentFilesQuery?.cancel()
        recentFilesQuery = nil
        recentFilesRead?.cancel()
        recentFilesRead = nil
        listing += 1
        if !keepLoading && loading { loading = false }
    }

    func reload(force: Bool = true) {
        guard observing, watcherSetup == nil else { return }
        let networkVolume = location?.volume?.smbURL != nil ? location?.volume : nil
        let target = directory ?? (networkVolume == nil ? nil : location?.availableURL)
        if let target, target == readingDirectory {
            refreshSchedule.submit(DirectoryChange(roots: [target], immediate: true))
            return
        }
        stopListing(keepLoading: target != nil && !isRecentFiles && resourceLibraryID == nil && remoteLocation == nil)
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
            reloadLibrary(version: version, force: force)
            return
        }
        guard let directory = target else {
            invalidateSearchResults()
            if let location { message = "「\(location.name)」离线 · \(location.url.path)" }
            discardDirectoryRows()
            return
        }

        let showHidden = showHidden
        let previous = completeListing.flatMap { $0.url == directory && $0.hidden == showHidden ? $0.identity : nil }
        let previousVersion = previous == nil ? nil : completeListing?.version
        let oldItems = directoryRows
        let previewsAllowed = previous == nil && !isSearch && sortColumn == nil
        readingDirectory = directory
        if !loading { loading = true }
        directoryRead = Task { [weak self] in
            do {
                let snapshot = try await DirectoryListingStore.shared.fetch(directory, hidden: showHidden, force: force,
                    onCached: { [weak self] cached in
                        guard let self, self.listing == version, self.readingDirectory == directory, previous == nil else { return }
                        self.cachedListingPreview = (version, directory, cached.entries)
                        self.completeListing = CompleteListing(directory, hidden: showHidden, snapshot: cached)
                        self.directoryRows = cached.entries
                        self.listingRevision += 1
                        self.updateRows(keepSelection: true, applyPending: false)
                    }, onPreview: { [weak self] preview in
                        guard let self, self.listing == version, self.readingDirectory == directory, previewsAllowed,
                              self.completeListing == nil, !self.isSearch, self.sortColumn == nil else { return }
                        self.directoryRows = preview
                        self.listingRevision += 1
                        self.updateRows(keepSelection: true, applyPending: false)
                    })
                let unchangedOnCurrent: Bool
                if previousVersion == snapshot.version {
                    unchangedOnCurrent = true
                } else if previous?.sameObject(as: snapshot.identity) == true {
                    unchangedOnCurrent = await Task.detached(priority: .userInitiated) {
                        oldItems.count == snapshot.entries.count && Set(oldItems) == Set(snapshot.entries)
                    }.value
                } else {
                    unchangedOnCurrent = false
                }
                let cachedPreview = self?.cachedListingPreview.flatMap {
                    $0.listing == version && $0.url == directory ? $0.entries : nil
                }
                let unchangedOnCached = if let cachedPreview {
                    await Task.detached(priority: .userInitiated) {
                        cachedPreview.count == snapshot.entries.count && Set(cachedPreview) == Set(snapshot.entries)
                    }.value
                } else {
                    false
                }
                let unchanged = unchangedOnCurrent || unchangedOnCached
                try Task.checkCancellation()
                guard let self, self.listing == version, self.readingDirectory == directory else { return }
                if let mount = networkVolume {
                    Library.shared.interruptedNetworkMounts.remove(mount.root.path)
                    self.directory = directory
                }
                if let previous, !previous.sameObject(as: snapshot.identity) {
                    self.invalidateSearchResults()
                    self.discardDirectoryRows()
                }
                if self.message != nil { self.message = nil }
                // A different pane may have reconciled more than one version since we left.
                let incremental = snapshot.baseVersion != nil && snapshot.baseVersion == self.completeListing?.version
                self.completeListing = CompleteListing(directory, hidden: showHidden, snapshot: snapshot)
                self.cachedListingPreview = nil
                self.readingDirectory = nil
                self.directoryRead = nil
                if !unchanged {
                    self.directoryRows = snapshot.entries
                    self.listingRevision += 1
                }
                let needsAttributeSort = self.sortColumn != nil && self.rowConfiguration?.attributeRevision != self.attributeGeneration
                if !self.isSearch, !unchanged || self.preparingRows || needsAttributeSort {
                    self.publishingListing = true
                    self.updateRows(changedPaths: incremental ? snapshot.changedPaths : [])
                } else {
                    self.loading = false
                    self.applyPendingSelection()
                }
                self.refreshSchedule.drain()
            } catch {
                let identity = await Task.detached(priority: .utility) { try? FileIdentity(directory, follow: true) }.value
                guard !Task.isCancelled, let self, self.listing == version, self.readingDirectory == directory else { return }
                self.readingDirectory = nil
                self.directoryRead = nil
                self.loading = false
                let interrupted = networkVolume != nil && SMBMount.connectionInterrupted(error)
                if interrupted, let mount = networkVolume { Library.shared.interruptedNetworkMounts.insert(mount.root.path) }
                if identity == nil && SMBMount.directoryMissing(error), let location = self.location {
                    self.directory = nil
                    self.message = "「\(location.name)」离线 · \(location.url.path)"
                } else {
                    self.message = "\(interrupted ? "网络连接已中断" : "无法读取") \(directory.path)\n\(error.localizedDescription)"
                }
                if interrupted || Self.accessDenied(error)
                    || identity.map({ current in self.completeListing?.identity.sameObject(as: current) == true }) != true {
                    self.invalidateSearchResults()
                    self.discardDirectoryRows()
                }
                self.refreshSchedule.drain()
            }
        }
    }

    private func discardDirectoryRows() {
        discardRenderedListing()
        if let previous = completeListing {
            let roots: Set<URL> = [previous.url]
            invalidateFileChanges(DirectoryChange(roots: roots))
            if Library.shared.settings.cachesFolderSizes == true {
                FolderSizeCache.shared.invalidate(paths: [], roots: roots)
            }
            outline.reset()
        }
        completeListing = nil
        cachedListingPreview = nil
        if !directoryRows.isEmpty || !rows.isEmpty {
            directoryRows = []
            listingRevision += 1
            selection = []
            clearPresentation()
        }
    }

    private func discardRenderedListing() {
        guard let version = completeListing?.storeVersion else { return }
        Self.renderedListings.removeAll { $0.listing.storeVersion == version }
    }

    private func rememberRenderedListing() {
        guard !hasSearch, !showsFileTree, !preparingRows, pendingRows == nil, presentation.treeRows == nil,
              let listing = completeListing, listing.url == directory, listing.hidden == showHidden,
              !directoryRows.isEmpty, directoryRows.count <= Self.maxRenderedRows,
              let configuration = rowConfiguration, configuration.revision == directoryRowsRevision,
              !configuration.search, configuration.filter.isEmpty, configuration.order.column == nil,
              configuration.order.folderSizes.isEmpty else { return }
        let version = listing.storeVersion
        guard DirectoryListingStore.shared.trackPresentation(version: version, discard: {
            Self.renderedListings.removeAll { $0.listing.storeVersion == version }
        }) else { return }
        let cached = RenderedListingCache(listing: listing, entries: directoryRows, presentation: presentation,
                                          configuration: configuration, saved: .now)
        Self.renderedListings.removeAll {
            $0.listing.storeVersion == version || $0.saved.duration(to: .now) >= DirectoryListingStore.retention
        }
        Self.renderedListings.insert(cached, at: 0)
        var count = Self.renderedListings.reduce(0) { $0 + $1.entries.count }
        while Self.renderedListings.count > Self.maxRenderedListings || count > Self.maxRenderedRows {
            count -= Self.renderedListings.removeLast().entries.count
        }
    }

    private func renderedListing(for target: HistoryLocation) -> RenderedListingCache? {
        guard target.remote == nil, target.resourceLibraryID == nil, !target.recentFiles,
              viewMode != .directoryTree, sortColumn == nil, let url = target.location?.url,
              target.location?.volume?.smbURL == nil else { return nil }
        // Keep aliases distinct. Row IDs and file actions refer to the displayed path.
        let order = rowOrder
        guard let index = Self.renderedListings.firstIndex(where: {
            $0.listing.url.path == url.path && $0.listing.hidden == showHidden && $0.configuration.order == order
                && $0.configuration.grouping == grouping && $0.saved.duration(to: .now) < DirectoryListingStore.retention
        }) else { return nil }
        let cached = Self.renderedListings.remove(at: index)
        Self.renderedListings.insert(cached, at: 0)
        return cached
    }

    private func restoreRenderedListing(_ cached: RenderedListingCache) {
        directoryRows = cached.entries
        completeListing = cached.listing
        let configuration = cached.configuration.withRevision(directoryRowsRevision)
        var presentation = cached.presentation
        presentation.contentChanged = true
        presentation.rowDifference = nil
        self.presentation = presentation
        rowConfiguration = configuration
        listingRevision += 1
        rowsRevision += 1
        DirectoryMetrics.event("Rows Presentation Cache Hit", count: presentation.rows.count)
    }

    private static func accessDenied(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return [Int(EACCES), Int(EPERM)].contains(error.code) }
        if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying !== error {
            return accessDenied(underlying)
        }
        return false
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
                        self.refreshSchedule.drain()
                    }
                }
            case .failure(let error):
                self.loading = false
                self.message = error.localizedDescription
                self.refreshSchedule.drain()
            }
        }
    }

    private func reloadLibrary(version: Int, affected: Set<String>? = nil, force: Bool) {
        guard let library = resourceLibrary else {
            message = "资料库已移除。"
            discardDirectoryRows()
            loading = false
            return
        }
        let hidden = showHidden
        let cached = libraryListings
        let errors = libraryErrors
        let hasSelection = !selection.isEmpty
        loading = true
        readingLibrary = true
        directoryRead = Task { [weak self] in
            let members = await Task.detached(priority: .userInitiated) {
                library.members.map { ($0, $0.availableURL) }
            }.value
            guard !Task.isCancelled else { return }
            var fragments: [String: [FileEntry]] = [:]
            var missing: [String: String] = [:]
            for (member, available) in members {
                guard !Task.isCancelled else { return }
                guard let url = available else {
                    missing[member.id] = member.url.path + " · 卷离线"
                    continue
                }
                if let affected, !affected.contains(url.path), !affected.contains(member.url.path) {
                    if let entries = cached[member.id] { fragments[member.id] = entries; continue }
                    if let error = errors[member.id] { missing[member.id] = error; continue }
                }
                do {
                    let snapshot = try await DirectoryListingStore.shared.fetch(url, hidden: hidden, force: force)
                    fragments[member.id] = snapshot.entries
                } catch {
                    if Task.isCancelled { return }
                    missing[member.id] = member.url.path + " · " + error.localizedDescription
                }
            }
            let entries = await Task.detached(priority: .userInitiated) { [fragments] in
                var seen: Set<String> = []
                return library.members.flatMap { member in
                    (fragments[member.id] ?? []).filter { seen.insert($0.id).inserted }
                }
            }.value
            guard !Task.isCancelled, let self, self.listing == version else { return }
            self.libraryListings = fragments
            self.libraryErrors = missing
            self.missingLibraryMembers = library.members.compactMap { missing[$0.id] }
            self.readingLibrary = false
            self.directoryRead = nil
            self.loading = false
            self.message = nil
            if self.directoryRows != entries {
                self.directoryRows = entries
                self.listingRevision += 1
                self.updateRows(keepSelection: hasSelection && affected == nil && self.presentation.rows.isEmpty)
            } else {
                self.applyPendingSelection()
            }
            self.refreshSchedule.drain()
        }
    }

    func setSort(_ sort: DirectorySort, ascending: Bool, byRecentAccess: Bool = false, globally: Bool = false) {
        let useRecentAccess = isRecentFiles && byRecentAccess
        guard sortsByRecentAccess != useRecentAccess || self.sort != sort || self.ascending != ascending || sortColumn != nil else { return }
        if isRecentFiles {
            recentFilesOrder = useRecentAccess ? nil : Order(sort: sort, ascending: ascending)
        } else {
            usesGlobalSort = globally
            folderOrder = Order(sort: sort, ascending: ascending)
            if globally {
                var settings = Library.shared.settings
                settings.fileSort = sort
                settings.fileSortAscending = ascending
                settings.fileSortColumn = nil
                Library.shared.settings = settings
            }
        }
        updateRows()
    }

    func setSort(column: DetailColumn, ascending: Bool, globally: Bool = false) {
        guard column != .check else { return }
        if let sort = column.directorySort {
            setSort(sort, ascending: ascending, globally: globally)
        } else if sortColumn != column || self.ascending != ascending {
            let order = Order(ascending: ascending, column: column)
            if isRecentFiles { recentFilesOrder = order }
            else {
                usesGlobalSort = globally
                folderOrder = order
                if globally {
                    var settings = Library.shared.settings
                    settings.fileSort = folderOrder.sort
                    settings.fileSortAscending = ascending
                    settings.fileSortColumn = column
                    Library.shared.settings = settings
                }
            }
            updateRows()
        }
    }

    func setGrouping(_ grouping: FileGrouping) {
        guard self.grouping != grouping else { return }
        self.grouping = grouping
        updateRows()
    }

    func useGlobalSort() {
        guard !isRecentFiles else { return }
        usesGlobalSort = true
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
        if searching { searching = false }
        if searchStopped != markStopped { searchStopped = markStopped }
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

    private var rowOrder: RowOrder {
        RowOrder(sort: sortsByRecentAccess ? nil : sort, column: sortColumn, ascending: ascending,
                 folderSizes: sort == .size && Library.shared.settings.cachesFolderSizes == true
                     ? FolderSizeCache.shared.cachedSizes : [:])
    }

    private func updateRows(keepSelection: Bool = false, applyPending: Bool = true, changedBranch: String? = nil,
                            changedPaths: Set<String> = []) {
        guard observing else { return }
        let tree = showsFileTree
        let order = rowOrder
        let configuration = RowConfiguration(revision: isSearch ? searchRowsRevision : directoryRowsRevision,
                                             search: isSearch, filter: scope == .current ? query : "",
                                             order: order, grouping: grouping, treeRevision: tree ? outline.revision : nil,
                                             attributeRevision: sortColumn == nil ? 0 : attributeGeneration)
        if let newest = pendingRows ?? currentRows, newest.configuration == configuration,
           newest.applyPending == applyPending, newest.keepSelection == keepSelection, !newest.cancel.isCancelled { return }
        if !preparingRows, configuration == rowConfiguration {
            finishRows(keepSelection: keepSelection, applyPending: applyPending)
            return
        }
        rowRequestRevision += 1
        currentRows?.cancel.cancel()
        let expanded = tree ? outline.listings : nil
        let treeUpdate = !preparingRows && pendingRows == nil
            ? changedBranch.map { TreeUpdate(parent: $0, fromRevision: rowsRevision) } : nil
        let cachedRows: [FileEntry]?
        if !tree, !isSearch, let listing = completeListing, let directory {
            cachedRows = Self.renderedListings.first(where: {
                $0.listing.version == listing.version && $0.listing.url.path == directory.path
                    && $0.configuration.matchesRows(as: configuration)
            })?.presentation.rows
        } else {
            cachedRows = nil
        }
        if cachedRows != nil { DirectoryMetrics.event("Rows Sort Cache Hit", count: cachedRows?.count ?? 0) }
        let request = RowRequest(
            revision: rowRequestRevision, source: isSearch ? searchRows : directoryRows,
            filter: configuration.filter, order: order, grouping: grouping,
            keepSelection: keepSelection, applyPending: applyPending, expandedDirectories: expanded,
            cachedVersions: tree ? outline.cachedVersions : [], rootRevision: directoryRowsRevision,
            treeCache: presentation.treeSort, treeUpdate: treeUpdate, configuration: configuration,
            previousConfiguration: rowConfiguration, previous: presentation, baseRevision: rowsRevision,
            changedPaths: changedPaths, cachedRows: cachedRows
        )
        let work = request.source.count + (expanded?.values.reduce(0) { $0 + $1.entries.count } ?? 0)
        if request.order.column == nil, work <= 128 {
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
        currentRows = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = autoreleasepool { request.prepare() }
            Task { @MainActor in
                guard let self else { return }
                self.preparingRows = false
                self.currentRows = nil
                if self.rowRequestRevision == request.revision, !request.cancel.isCancelled {
                    self.applyRows(result, for: request)
                }
                self.preparePendingRows()
            }
        }
    }

    private func cancelRowPreparation() {
        rowRequestRevision += 1
        pendingRows = nil
        currentRows?.cancel.cancel()
        rowConfiguration = nil
    }

    private func clearPresentation() {
        cancelRowPreparation()
        if !presentation.rows.isEmpty { rowsRevision += 1 }
        presentation = RowPresentation()
    }

    private func applyRows(_ result: RowPresentation, for request: RowRequest) {
        let stage = DirectoryMetrics.begin("Publish Rows", count: result.rows.count)
        defer { DirectoryMetrics.end("Publish Rows", stage) }
        if result.contentChanged { rowsRevision += 1 }
        presentation = result
        rowConfiguration = request.configuration
        finishRows(keepSelection: request.keepSelection, applyPending: request.applyPending)
    }

    private func finishRows(keepSelection: Bool, applyPending: Bool) {
        if !keepSelection, !selection.isEmpty {
            let indexes = presentation.indexes
            let retained = selection.filter { indexes[$0] != nil }
            if retained.count != selection.count { selection = retained }
        }
        if applyPending { applyPendingSelection() }
        if publishingListing {
            publishingListing = false
            loading = false
        }
        if restoreScroll, !rows.isEmpty {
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

    func isTreeExpanded(_ entry: FileEntry) -> Bool {
        outline.isExpanded(entry.id)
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
        let indexes = presentation.indexes
        let arrived = paths.filter { indexes[$0] != nil }
        if selection != arrived { selection = arrived }
        pendingSelection = paths.subtracting(arrived)
        if !arrived.isEmpty { revealSelection += 1 }
    }
}
