import AppKit
import FileCore
import QuickLookThumbnailing
import SwiftUI

@MainActor
protocol FileInputSurface: AnyObject {
    var actions: FileSurface.Coordinator? { get set }
    func fileIndex(at point: NSPoint) -> Int?
}

@MainActor
enum FileDragSelection {
    static let stackType = "io.github.llmstudy.sugarbarn.stack-drag"
    static var references: [String: FileReference] = [:]

    static func writer(for url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setString(url.path, forType: .init(stackType))
        return item
    }

    static func sources(for info: NSDraggingInfo) -> [FileReference]? {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if info.draggingSource is FileInputSurface {
            let captured = urls.compactMap { references[$0.path] }
            return captured.count == urls.count ? captured : nil
        }
        return urls.map { FileReference($0) }
    }
}

final class FileTable: NSTableView, FileInputSurface {
    weak var actions: FileSurface.Coordinator?
    override func becomeFirstResponder() -> Bool {
        actions?.activate()
        return super.becomeFirstResponder()
    }
    override func keyDown(with event: NSEvent) {
        if window?.firstResponder === self && actions?.key(event) == true { return }
        super.keyDown(with: event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.contains(.command), actions?.key(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
    func fileIndex(at point: NSPoint) -> Int? {
        let index = row(at: convert(point, from: nil))
        return index >= 0 ? index : nil
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        event.type == .rightMouseDown ? nil : actions?.menu(index: fileIndex(at: event.locationInWindow))
    }
    override func rightMouseDown(with event: NSEvent) { actions?.beginRightClick(event, index: fileIndex(at: event.locationInWindow)) }
    override func rightMouseDragged(with event: NSEvent) { actions?.dragRightClick(event) }
    override func rightMouseUp(with event: NSEvent) { actions?.endRightClick(event, in: self) }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        actions?.clearDrag()
    }
}

final class FileTableRow: NSTableRowView {
    var theme = AppTheme.standard
    var isAlternate = false {
        didSet { if oldValue != isAlternate { needsDisplay = true } }
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        theme == .standard ? super.interiorBackgroundStyle : .normal
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard let palette = theme.palette else { super.drawBackground(in: dirtyRect); return }
        if isAlternate {
            palette.chrome.withAlphaComponent(0.36).setFill()
            dirtyRect.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard let palette = theme.palette else { super.drawSelection(in: dirtyRect); return }
        palette.selection.withAlphaComponent(isEmphasized ? 1 : 0.65).setFill()
        dirtyRect.fill()
    }
}

private final class FileNameCell: NSTableCellView {
    static let iconSide: CGFloat = 17

    let disclosure = FileDisclosureButton()
    var indentation: NSLayoutConstraint?
}

private final class FileDisclosureButton: NSButton {
    private var hoverArea: NSTrackingArea?
    private var hovering = false {
        didSet { if oldValue != hovering { needsDisplay = true } }
    }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
        hovering = window.map { visibleRect.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if hovering, window?.isKeyWindow == true {
            NSColor.labelColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
        }
        super.draw(dirtyRect)
    }
}

final class FileGrid: NSCollectionView, FileInputSurface {
    weak var actions: FileSurface.Coordinator?
    override func becomeFirstResponder() -> Bool {
        actions?.activate()
        return super.becomeFirstResponder()
    }
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2, let index = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            if let row = actions?.row(for: index) { actions?.open(row) }
        }
    }
    override func keyDown(with event: NSEvent) {
        if actions?.key(event) == true { return }
        super.keyDown(with: event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.contains(.command), actions?.key(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
    func fileIndex(at point: NSPoint) -> Int? { indexPathForItem(at: convert(point, from: nil)).flatMap { actions?.row(for: $0) } }
    override func menu(for event: NSEvent) -> NSMenu? {
        event.type == .rightMouseDown ? nil : actions?.menu(index: fileIndex(at: event.locationInWindow))
    }
    override func rightMouseDown(with event: NSEvent) { actions?.beginRightClick(event, index: fileIndex(at: event.locationInWindow)) }
    override func rightMouseDragged(with event: NSEvent) { actions?.dragRightClick(event) }
    override func rightMouseUp(with event: NSEvent) { actions?.endRightClick(event, in: self) }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        actions?.clearDrag()
    }
}

final class EntryHeader: NSTableHeaderView {
    weak var actions: FileSurface.Coordinator?
    override func mouseDown(with event: NSEvent) {
        if column(at: convert(event.locationInWindow, from: nil)) == 0, actions?.checkboxes == true {
            actions?.toggleVisible()
        } else { super.mouseDown(with: event) }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        event.type == .rightMouseDown ? nil : actions?.headerMenu(column(at: convert(event.locationInWindow, from: nil)))
    }
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point), let menu = actions?.headerMenu(column(at: point)) {
            menu.popUpContextMenu(at: point, in: self)
        }
    }
}

final class EntryNameField: NSTextField {
    func selectName(includingExtension: Bool) {
        selectText(nil)
        guard let editor = currentEditor() as? NSTextView else { return }
        let text = editor.string as NSString
        let ext = includingExtension ? "" : text.pathExtension
        let count = text.length
        editor.setSelectedRange(NSRange(location: 0, length: ext.isEmpty ? count : count - (ext as NSString).length - 1))
    }
}

final class IconItem: NSCollectionViewItem {
    var theme = AppTheme.standard
    var reference: String?
    var request: QLThumbnailGenerator.Request?
    var showingThumbnail = false
    let name = NSTextField(wrappingLabelWithString: "")
    let location = NSTextField(labelWithString: "")
    let icon = NSImageView()
    let check = NSButton(checkboxWithTitle: "", target: nil, action: nil)

    override func loadView() {
        view = NSView()
        imageView = icon
        textField = name
        view.wantsLayer = true
        view.layer?.cornerRadius = 6
        name.alignment = .center
        name.font = .systemFont(ofSize: 12)
        name.maximumNumberOfLines = 2
        name.lineBreakMode = .byTruncatingTail
        location.alignment = .center
        location.font = .systemFont(ofSize: 10)
        location.textColor = .secondaryLabelColor
        location.lineBreakMode = .byTruncatingMiddle
        icon.imageScaling = .scaleProportionallyUpOrDown
        for child in [icon, name, location, check] { view.addSubview(child); child.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            icon.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            icon.widthAnchor.constraint(equalToConstant: 50), icon.heightAnchor.constraint(equalToConstant: 50),
            name.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 5),
            name.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 3),
            name.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -3),
            location.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
            location.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            location.trailingAnchor.constraint(equalTo: name.trailingAnchor),
            check.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            check.topAnchor.constraint(equalTo: view.topAnchor, constant: 4)
        ])
    }

    override var isSelected: Bool { didSet { paint() } }

    func paint() {
        guard isViewLoaded else { return }
        let highlight = theme.palette?.selection ?? NSColor.controlAccentColor.withAlphaComponent(0.22)
        view.layer?.backgroundColor = isSelected ? highlight.cgColor : NSColor.clear.cgColor
        check.state = isSelected ? .on : .off
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        reference = nil
        showingThumbnail = false
    }
}

final class FileGroupHeader: NSView {
    let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }
}

struct FileSurface: NSViewRepresentable {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let browser: Browser
    let pane: Pane
    let entries: [FileEntry]
    let selection: Set<String>
    let extensions: Bool
    let checkboxes: Bool
    let search: Bool
    let sort: DirectorySort
    let ascending: Bool
    let visibleColumns: Set<DetailColumn>
    var sortColumn: DetailColumn?
    var sortsByRecentAccess = false
    let columnWidths: [DetailColumn: CGFloat]
    let grouping: FileGrouping
    let renameRequest: Int
    let focusRequest: Int
    let revealSelection: Int
    let scrollRequest: Int
    let marked: Set<String>
    var folderSizesEnabled = false
    var listingRevision = 0
    var rowsRevision = 0
    var rowIndexes: [String: Int] = [:]
    var treeRows: [String: Pane.TreeRow]?
    var treeUpdate: Pane.TreeUpdate?
    var fileIconTheme = FileIconTheme.system
    var fileIconThemeRevision = 0

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.contentView.postsBoundsChangedNotifications = true
        if pane.viewMode != .icons { context.coordinator.makeTable(in: scroll) }
        else { context.coordinator.makeGrid(in: scroll) }
        context.coordinator.attach(scroll)
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.apply(self)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSCollectionViewDataSource,
        NSCollectionViewDelegate, NSTextFieldDelegate {
        private var source: FileSurface
        private var appliedWidths: [DetailColumn: CGFloat] = [:]
        private var rows: [FileEntry] = []
        private var rowByID: [String: Int] = [:]
        private static let metadataQueue = DispatchQueue(label: "com.sugarbarn.file-detail-metadata", qos: .utility)
        private let metadataCache = NSCache<NSString, FileDetailMetadata>()
        private struct PendingThumbnail {
            weak var item: IconItem?
            let id: String
            let url: URL
        }
        private var pendingThumbnails: [ObjectIdentifier: PendingThumbnail] = [:]
        private var activeThumbnails: [ObjectIdentifier: QLThumbnailGenerator.Request] = [:]
        private var metadataRequests: Set<String> = []
        private var metadataCancellation = CancellationFlag()
        private var groupHeaders: [Int: String] = [:]
        private var sectionStarts = [0]
        private var gridPaths: [IndexPath] = []
        private var syncing = false
        private var mode: PaneViewMode
        private var editing: (entry: FileEntry, reference: FileReference)?
        private var canceledEdit = false
        private var offsetObserver: NSObjectProtocol?
        private weak var scroll: NSScrollView?
        private weak var table: FileTable?
        private weak var grid: FileGrid?
        private weak var checkedHeader: EntryHeader?
        private var typeField: NSTextField?
        private var typeTimeout: Task<Void, Never>?
        private var requestedFocus = -1
        private var requestedRename = -1
        private var requestedReveal = -1
        private var requestedOffset = -1
        private var remoteDropTarget: FileReference?
        private var remoteDropOperation: TransferKind?
        private struct RightClick {
            let origin: NSPoint
            let entry: FileEntry?
            var references: [FileReference]?
        }
        private var rightClick: RightClick?
        var checkboxes: Bool { source.checkboxes }

        init(_ source: FileSurface) {
            self.source = source
            mode = source.pane.viewMode
            metadataCache.countLimit = 512
        }

        func makeTable(in scroll: NSScrollView) {
            let view = FileTable()
            view.actions = self
            view.allowsMultipleSelection = true
            view.allowsEmptySelection = true
            view.usesAlternatingRowBackgroundColors = true
            view.rowHeight = 27
            view.style = .fullWidth
            view.intercellSpacing = NSSize(width: 8, height: 1)
            appliedWidths = source.columnWidths
            view.columnAutoresizingStyle = .noColumnAutoresizing
            view.delegate = self
            view.dataSource = self
            view.target = self
            view.doubleAction = #selector(doubleClicked)
            let header = EntryHeader()
            header.actions = self
            view.headerView = header
            checkedHeader = header
            for detail in DetailColumn.allCases {
                let column = NSTableColumn(identifier: .init(detail.rawValue))
                column.title = detail.title
                column.minWidth = detail.minimumWidth
                column.width = appliedWidths[detail] ?? detail.width
                column.isHidden = detail == .check ? !source.checkboxes
                    : detail != .name && !source.visibleColumns.contains(detail)
                column.resizingMask = detail == .name ? [.autoresizingMask, .userResizingMask] : .userResizingMask
                if detail != .check { column.sortDescriptorPrototype = NSSortDescriptor(key: detail.rawValue, ascending: true) }
                if detail == .check {
                    column.maxWidth = detail.width
                    column.resizingMask = []
                    column.headerToolTip = "选择所有可见项目"
                }
                view.addTableColumn(column)
            }
            view.registerForDraggedTypes([.fileURL, RemoteDrag.pasteboardType])
            view.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
            view.setDraggingSourceOperationMask(.copy, forLocal: false)
            view.setAccessibilityLabel(source.pane.showsFileTree ? "文件目录树" : "文件详情列表")
            scroll.hasHorizontalScroller = true
            scroll.documentView = view
            table = view
        }

        func makeGrid(in scroll: NSScrollView) {
            let layout = NSCollectionViewFlowLayout()
            layout.itemSize = Self.gridItemSize(search: source.search)
            layout.minimumInteritemSpacing = 5
            layout.minimumLineSpacing = 8
            layout.sectionInset = NSEdgeInsets(top: 8, left: 9, bottom: 8, right: 9)
            let view = FileGrid()
            view.actions = self
            view.collectionViewLayout = layout
            view.isSelectable = true
            view.allowsMultipleSelection = true
            view.dataSource = self
            view.delegate = self
            view.register(IconItem.self, forItemWithIdentifier: .init("icon"))
            view.register(FileGroupHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                          withIdentifier: .init("group"))
            view.register(NSView.self, forSupplementaryViewOfKind: NSCollectionView.elementKindInterItemGapIndicator,
                          withIdentifier: .init("gap"))
            view.registerForDraggedTypes([.fileURL, RemoteDrag.pasteboardType])
            view.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
            view.setDraggingSourceOperationMask(.copy, forLocal: false)
            view.setAccessibilityLabel("文件图标视图")
            scroll.documentView = view
            grid = view
        }

        func attach(_ scroll: NSScrollView) {
            self.scroll = scroll
            offsetObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                object: scroll.contentView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, !self.syncing, !self.rows.isEmpty, let scroll = self.scroll else { return }
                        self.source.pane.offsets[self.mode] = scroll.contentView.bounds.origin
                    }
                }
        }

        func detach() {
            if let offsetObserver { NotificationCenter.default.removeObserver(offsetObserver) }
            typeTimeout?.cancel()
            metadataCancellation.cancel()
            for request in activeThumbnails.values { QLThumbnailGenerator.shared.cancel(request) }
            activeThumbnails = [:]
            pendingThumbnails = [:]
            if rightClick?.references != nil { source.browser.cancelStackDrag() }
        }

        func apply(_ next: FileSurface) {
            let initial = requestedFocus == -1
            let dataChanged = initial || source.rowsRevision != next.rowsRevision
            let groupsChanged = dataChanged || source.grouping != next.grouping
            let appearanceChanged = source.extensions != next.extensions || source.search != next.search
                || source.theme != next.theme
                || source.checkboxes != next.checkboxes || source.marked != next.marked
            let changed = groupsChanged || appearanceChanged
            let refreshSizes = source.folderSizesEnabled != next.folderSizesEnabled
                || (next.folderSizesEnabled && source.listingRevision != next.listingRevision)
            let metadataColumns = next.visibleColumns.intersection(FileDetailMetadata.columns)
            let refreshMetadata = source.visibleColumns.intersection(FileDetailMetadata.columns) != metadataColumns
                || (!metadataColumns.isEmpty && source.listingRevision != next.listingRevision)
            let columnsChanged = source.visibleColumns != next.visibleColumns || source.checkboxes != next.checkboxes
            let old = source
            source = next
            syncing = true
            defer { syncing = false }
            if refreshMetadata {
                metadataCancellation.cancel()
                metadataCancellation = CancellationFlag()
                metadataCache.removeAllObjects()
                metadataRequests.removeAll()
            }
            if initial || old.theme != next.theme { applyTheme() }
            if initial || columnsChanged || appliedWidths != next.columnWidths, let table {
                applyColumns(to: table)
            }
            if dataChanged {
                rows = next.entries
                rowByID = next.rowIndexes
            }
            if groupsChanged {
                updateGroups()
                if let layout = grid?.collectionViewLayout as? NSCollectionViewFlowLayout {
                    layout.headerReferenceSize = NSSize(width: 10, height: groupHeaders.isEmpty ? 0 : 24)
                }
            }
            if changed, editing == nil {
                if let table {
                    if initial || appearanceChanged || columnsChanged || refreshSizes || refreshMetadata ||
                        !applyTreeUpdate(to: table, from: old, to: next) {
                        table.reloadData()
                    }
                }
                grid?.reloadData()
            }
            if old.search != next.search, let layout = grid?.collectionViewLayout as? NSCollectionViewFlowLayout {
                layout.itemSize = Self.gridItemSize(search: next.search)
                layout.invalidateLayout()
            }
            if (refreshSizes || refreshMetadata) && !changed, editing == nil { table?.reloadData() }
            if old.fileIconTheme != next.fileIconTheme || old.fileIconThemeRevision != next.fileIconThemeRevision ||
                old.colorScheme != next.colorScheme { refreshVisibleIcons() }
            let selectionChanged = changed || old.selection != next.selection
            let indexes = IndexSet(next.selection.compactMap { rowByID[$0] })
            if editing == nil && (selectionChanged || old.theme != next.theme) {
                if let table {
                    if table.selectedRowIndexes != indexes { table.selectRowIndexes(indexes, byExtendingSelection: false) }
                    if next.checkboxes, let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "check" }) {
                        let range = table.rows(in: table.visibleRect)
                        if range.location != NSNotFound {
                            for index in range.location..<NSMaxRange(range) {
                                (table.view(atColumn: column, row: index, makeIfNecessary: false) as? NSButton)?.state =
                                    indexes.contains(index) ? .on : .off
                            }
                        }
                    }
                }
                if let grid {
                    let set = Set(indexes.compactMap { gridPaths.indices.contains($0) ? gridPaths[$0] : nil })
                    if grid.selectionIndexPaths != set { grid.selectionIndexPaths = set }
                    for case let item as IconItem in grid.visibleItems() {
                        item.theme = next.theme
                        item.paint()
                    }
                }
            }
            let visibleCount = indexes.count
            table?.tableColumn(withIdentifier: .init("check"))?.title = visibleCount == 0 ? "☐" : visibleCount == rows.count ? "☑" : "⊟"
            table?.tableColumn(withIdentifier: .init("check"))?.headerToolTip = "选择可见项目 · \(visibleCount)/\(rows.count)"
            if selectionChanged { checkedHeader?.needsDisplay = true }
            if old.sort != next.sort || old.sortColumn != next.sortColumn || old.ascending != next.ascending ||
                old.sortsByRecentAccess != next.sortsByRecentAccess || initial {
                let column = next.sortColumn ?? DetailColumn.allCases.first { $0.directorySort == next.sort }
                table?.sortDescriptors = next.sortsByRecentAccess ? [] : column.map {
                    [NSSortDescriptor(key: $0.rawValue, ascending: next.ascending)]
                } ?? []
            }
            if initial {
                requestedRename = next.renameRequest
                requestedReveal = next.revealSelection
            }
            if requestedOffset != next.scrollRequest {
                requestedOffset = next.scrollRequest
                let offset = next.pane.offsets[mode]
                if let scroll {
                    DispatchQueue.main.async {
                        scroll.layoutSubtreeIfNeeded()
                        let clip = scroll.contentView
                        let start = CGPoint(x: -clip.contentInsets.left, y: -clip.contentInsets.top)
                        clip.scroll(to: offset ?? start)
                        scroll.reflectScrolledClipView(clip)
                    }
                }
            }
            if requestedFocus != next.focusRequest {
                requestedFocus = next.focusRequest
                if next.browser.pane.id == next.pane.id, next.browser.focusTarget == .files { requestFocus() }
            }
            if requestedReveal != next.revealSelection {
                requestedReveal = next.revealSelection
                if let row = indexes.first { scrollTo(row) }
            }
            if requestedRename != next.renameRequest {
                requestedRename = next.renameRequest
                DispatchQueue.main.async { [weak self] in self?.beginRename() }
            }
        }

        private func applyTreeUpdate(to table: NSTableView, from old: FileSurface, to next: FileSurface) -> Bool {
            guard let update = next.treeUpdate, update.fromRevision == old.rowsRevision,
                  let parent = old.rowIndexes[update.parent], next.rowIndexes[update.parent] == parent,
                  let depth = old.treeRows?[update.parent]?.depth, next.treeRows?[update.parent]?.depth == depth,
                  table.numberOfRows == old.entries.count else { return false }
            func descendantRange(in surface: FileSurface) -> Range<Int> {
                var end = parent + 1
                while end < surface.entries.count, let row = surface.treeRows?[surface.entries[end].id], row.depth > depth {
                    end += 1
                }
                return (parent + 1)..<end
            }
            let removed = descendantRange(in: old)
            let inserted = descendantRange(in: next)
            // AppKit can rebuild thousands of rows faster than applying a large edit batch.
            guard removed.count + inserted.count <= 512 else { return false }
            guard old.entries.count - removed.count == next.entries.count - inserted.count else { return false }
            if !removed.isEmpty || !inserted.isEmpty {
                table.beginUpdates()
                if !removed.isEmpty { table.removeRows(at: IndexSet(integersIn: removed), withAnimation: []) }
                if !inserted.isEmpty { table.insertRows(at: IndexSet(integersIn: inserted), withAnimation: []) }
                table.endUpdates()
                let visible = table.rows(in: table.visibleRect)
                if visible.location != NSNotFound {
                    for row in visible.location..<NSMaxRange(visible) {
                        (table.rowView(atRow: row, makeIfNecessary: false) as? FileTableRow)?.isAlternate = row % 2 != 0
                    }
                }
            }
            if let name = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == DetailColumn.name.rawValue }) {
                table.reloadData(forRowIndexes: IndexSet(integer: parent), columnIndexes: IndexSet(integer: name))
            }
            return true
        }

        private func fileIcon(_ entry: FileEntry) -> NSImage {
            IconCache.icon(for: entry, theme: source.fileIconTheme, light: source.colorScheme == .light)
        }

        private func refreshVisibleIcons() {
            if let table {
                let column = table.column(withIdentifier: .init(DetailColumn.name.rawValue))
                if column >= 0 {
                    table.enumerateAvailableRowViews { _, row in
                        if self.rows.indices.contains(row),
                           let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView {
                            cell.imageView?.image = self.fileIcon(self.rows[row])
                        }
                    }
                }
            }
            for case let item as IconItem in grid?.visibleItems() ?? [] where !item.showingThumbnail {
                if let id = item.reference, let row = rowByID[id] {
                    item.icon.image = fileIcon(rows[row])
                }
            }
        }

        private func applyColumns(to table: NSTableView) {
            appliedWidths = source.columnWidths
            table.columnAutoresizingStyle = .noColumnAutoresizing
            for column in table.tableColumns {
                guard let detail = DetailColumn(rawValue: column.identifier.rawValue) else { continue }
                column.isHidden = detail == .check ? !source.checkboxes
                    : detail != .name && !source.visibleColumns.contains(detail)
                column.width = appliedWidths[detail] ?? detail.width
            }
            if appliedWidths.isEmpty, let name = table.tableColumn(withIdentifier: .init(DetailColumn.name.rawValue)),
               let scroll = table.enclosingScrollView {
                let occupied = table.tableColumns.filter { !$0.isHidden && $0 != name }
                    .reduce(CGFloat.zero) { $0 + $1.width + table.intercellSpacing.width }
                name.width = max(DetailColumn.name.width, scroll.contentSize.width - occupied - table.intercellSpacing.width)
                table.columnAutoresizingStyle = .reverseSequentialColumnAutoresizingStyle
            }
            table.tile()
        }

        private func applyTheme() {
            let palette = source.theme.palette
            scroll?.backgroundColor = palette?.surface ?? .controlBackgroundColor
            table?.backgroundColor = palette?.surface ?? .controlBackgroundColor
            table?.usesAlternatingRowBackgroundColors = palette == nil
            table?.enumerateAvailableRowViews { row, _ in
                if let row = row as? FileTableRow {
                    row.theme = self.source.theme
                    row.needsDisplay = true
                }
            }
            grid?.backgroundColors = [palette?.surface ?? .controlBackgroundColor]
        }

        private var responder: NSView? { table ?? grid }

        private func updateGroups() {
            groupHeaders = [:]
            sectionStarts = [0]
            gridPaths = []
            guard grid != nil || source.grouping == .type else { return }
            var lastTitle: String?
            for (row, entry) in rows.enumerated() {
                let title = source.grouping.title(for: entry)
                if let title, title != lastTitle {
                    groupHeaders[row] = title
                    if row > 0 { sectionStarts.append(row) }
                }
                lastTitle = title
                if grid != nil {
                    gridPaths.append(IndexPath(item: row - (sectionStarts.last ?? 0), section: sectionStarts.count - 1))
                }
            }
        }

        func row(for path: IndexPath) -> Int? {
            guard path.count == 2, sectionStarts.indices.contains(path.section) else { return nil }
            let row = sectionStarts[path.section] + path.item
            guard rows.indices.contains(row), gridPaths[row] == path else { return nil }
            return row
        }

        private func requestFocus() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let view = self.responder,
                      self.source.browser.pane.id == self.source.pane.id,
                      self.source.browser.focusTarget == .files else { return }
                view.window?.makeFirstResponder(view)
            }
        }

        func activate() { source.browser.activate(source.pane) }

        private func scrollTo(_ row: Int) {
            table?.scrollRowToVisible(row)
            if gridPaths.indices.contains(row) {
                grid?.scrollToItems(at: [gridPaths[row]], scrollPosition: .nearestVerticalEdge)
            }
        }

        func open(_ row: Int) {
            guard rows.indices.contains(row) else { return }
            activate()
            source.browser.open([rows[row]])
        }

        @objc private func doubleClicked() { if let table { open(table.clickedRow) } }

        func menu(index: Int?) -> NSMenu {
            let entries = menuEntries(index: index)
            return source.browser.contextMenu(pane: source.pane, entries: entries)
        }

        private func menuEntries(index: Int?) -> [FileEntry] {
            activate()
            if let index, rows.indices.contains(index) {
                let entry = rows[index]
                if !source.pane.selection.contains(entry.id) {
                    source.pane.selection = [entry.id]
                    table?.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                    if gridPaths.indices.contains(index) { grid?.selectionIndexPaths = [gridPaths[index]] }
                }
                return source.pane.selected
            }
            return []
        }

        func beginRightClick(_ event: NSEvent, index: Int?) {
            rightClick = RightClick(origin: event.locationInWindow, entry: index.flatMap {
                rows.indices.contains($0) ? rows[$0] : nil
            })
        }

        func dragRightClick(_ event: NSEvent) {
            guard var gesture = rightClick, gesture.references == nil, let entry = gesture.entry else { return }
            let point = event.locationInWindow
            guard hypot(point.x - gesture.origin.x, point.y - gesture.origin.y) >= 5 else { return }
            let entries = menuEntries(index: rowByID[entry.id])
            guard !entries.isEmpty else { return }
            let references = entries.map { FileReference($0.url) }
            gesture.references = references
            rightClick = gesture
            source.browser.beginStackDrag(references)
        }

        func endRightClick(_ event: NSEvent, in view: NSView) {
            guard let gesture = rightClick else { return }
            rightClick = nil
            let point = event.locationInWindow
            let browser = source.browser
            if gesture.references != nil, browser.stackContains(point, in: event.window), browser.acceptStackDrag() { return }
            let recentFolder = gesture.references == nil ? nil : browser.recentFolder(at: point, in: event.window)
            if gesture.references != nil { browser.cancelStackDrag() }
            guard let window = view.window, let content = window.contentView,
                  content.bounds.contains(content.convert(point, from: nil)) else { return }
            let entries = menuEntries(index: gesture.entry.flatMap { rowByID[$0.id] })
            let popup = browser.contextMenu(pane: source.pane, entries: entries)
            if let references = gesture.references {
                let target = recentFolder == nil ? dropDirectory(at: point, in: content, sources: references) : recentFolder?.availableURL
                let duplicate = browser.duplicateCommand(references, in: target)
                popup.insertItem(ActionMenuItem(duplicate), at: 0)
                if recentFolder != nil {
                    let moving = target.map { directory in
                        references.contains {
                            $0.location.url.deletingLastPathComponent().resolvingSymlinksInPath() != directory.resolvingSymlinksInPath()
                        }
                    } ?? false
                    let reason = duplicate.reason ?? (moving ? nil : "项目已在此文件夹")
                    popup.insertItem(ActionMenuItem(FileCommand(title: "移动到此文件夹", icon: "arrow.right", reason: reason) {
                        if let target { browser.transfer(references, to: target, kind: .move) }
                    }), at: 1)
                }
                let commands = recentFolder == nil ? 1 : 2
                if popup.items.count > commands { popup.insertItem(.separator(), at: commands) }
            }
            popup.popUpContextMenu(at: view.convert(point, from: nil), in: view)
        }

        private func dropDirectory(at point: NSPoint, in content: NSView, sources: [FileReference]) -> URL? {
            var view = content.hitTest(content.convert(point, from: nil))
            while let current = view {
                if let surface = current as? FileInputSurface, let actions = surface.actions {
                    let destination = actions.destination(surface.fileIndex(at: point) ?? -1)
                    if let destination, sources.contains(where: { $0.location.url.path == destination.path }) {
                        return actions.source.pane.directory
                    }
                    return destination
                }
                view = current.superview
            }
            return source.pane.directory
        }

        func headerMenu(_ column: Int) -> NSMenu {
            source.browser.configuredMenu(.column, defaults: source.browser.columnMenu(source.pane))
        }

        func showKeyboardMenu() {
            guard let view = responder else { return }
            let index = source.pane.selected.first.flatMap { rowByID[$0.id] }
            let point = index.flatMap { table?.rect(ofRow: $0).origin } ?? CGPoint(x: 8, y: 8)
            let visible = view.visibleRect
            let anchor = NSPoint(x: max(point.x, visible.minX + 4),
                                 y: min(max(point.y, visible.minY + 4), visible.maxY - 4))
            menu(index: index).popUpContextMenu(at: anchor, in: view)
        }

        func key(_ event: NSEvent) -> Bool {
            if event.keyCode == 110 || event.charactersIgnoringModifiers?.unicodeScalars.first?.value == UInt32(NSMenuFunctionKey),
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                showKeyboardMenu()
                return true
            }
            if let treeRows = source.treeRows, let entry = source.pane.selected.first,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                if event.keyCode == 124, entry.browsable, treeRows[entry.id]?.expanded == false {
                    source.pane.setTreeExpanded(entry, expanded: true)
                    return true
                }
                if event.keyCode == 123 {
                    if treeRows[entry.id]?.expanded == true {
                        source.pane.setTreeExpanded(entry, expanded: false)
                    } else if let parentRow = rowByID[entry.url.deletingLastPathComponent().path] {
                        table?.selectRowIndexes(IndexSet(integer: parentRow), byExtendingSelection: false)
                        scrollTo(parentRow)
                    }
                    return true
                }
            }
            if source.pane.viewMode == .columns, !source.pane.showsSource,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                if event.keyCode == 123, let directory = source.pane.directory, let parent = source.pane.columnAncestors.last {
                    activate()
                    source.browser.navigate(LocationReference(parent), in: source.pane, selecting: [directory.path])
                    return true
                }
                if event.keyCode == 124, let entry = source.pane.selected.first, entry.browsable {
                    activate()
                    guard (try? FileEntry(URL(fileURLWithPath: entry.url.path)).browsable) == true else {
                        showError("目录已变更", entry.url.path)
                        source.pane.reload()
                        return true
                    }
                    source.browser.navigate(LocationReference(entry.url), in: source.pane)
                    return true
                }
            }
            let modifiers = event.modifierFlags.intersection([.command, .control, .option])
            if event.keyCode == 48, modifiers.isEmpty {
                if event.modifierFlags.contains(.shift) { source.browser.focus(.sidebar) }
                else { source.browser.focus(.address) }
                return true
            }
            if modifiers.isEmpty, let chars = event.characters, chars.unicodeScalars.contains(where: {
                !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
            }) {
                beginType(event)
                return true
            }
            return false
        }

        private func beginType(_ event: NSEvent) {
            guard let scroll, let window = scroll.window else { return }
            if typeField == nil {
                let field = NSTextField(frame: NSRect(x: 9, y: 7, width: 200, height: 24))
                field.placeholderString = "键入文件名定位"
                field.setAccessibilityLabel("键入文件名定位")
                field.font = .systemFont(ofSize: 12)
                field.delegate = self
                field.focusRingType = .default
                scroll.addSubview(field)
                typeField = field
                window.makeFirstResponder(field)
            }
            typeField?.currentEditor()?.keyDown(with: event)
            resetTypeTimeout()
        }

        private func resetTypeTimeout() {
            typeTimeout?.cancel()
            typeTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                if (self.typeField?.currentEditor() as? NSTextView)?.hasMarkedText() == true { self.resetTypeTimeout() }
                else { self.endType() }
            }
        }

        private func endType(focus: Bool = true) {
            typeTimeout?.cancel()
            let field = typeField
            typeField = nil
            field?.removeFromSuperview()
            if focus { requestFocus() }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField, field === typeField else { return }
            let query = field.stringValue
            if !query.isEmpty {
                let candidate = rows.firstIndex { $0.name.range(of: query, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil }
                    ?? rows.firstIndex { DirectoryReader.matches($0.name, query: query) }
                if let candidate {
                    source.pane.selection = [rows[candidate].id]
                    scrollTo(candidate)
                }
            }
            resetTypeTimeout()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if control === typeField, [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:))].contains(commandSelector) {
                if textView.hasMarkedText() { return false }
                endType()
                return true
            }
            if control is EntryNameField, commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                canceledEdit = true
                requestFocus()
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if field === typeField { endType(focus: false); return }
            guard let (entry, reference) = editing, field is EntryNameField else { return }
            editing = nil
            let newName = field.stringValue
            field.isEditable = false
            if canceledEdit {
                field.stringValue = entry.displayName(showExtensions: source.extensions)
                canceledEdit = false
            } else { source.browser.rename(entry, reference: reference, to: newName, pane: source.pane) }
            field.stringValue = entry.displayName(showExtensions: source.extensions)
            field.removeFromSuperviewIfOverlay()
            if editing == nil {
                syncing = true
                table?.reloadData()
                syncing = false
            }
            if source.browser.pane.id == source.pane.id { requestFocus() }
        }

        private func beginRename() {
            guard let reference = source.pane.renameItem,
                  let row = rowByID[reference.location.id] else { return }
            source.pane.renameItem = nil
            let entry = rows[row]
            scrollTo(row)
            if let table, let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == "name" }),
               let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView,
               let field = cell.textField as? EntryNameField {
                editing = (entry, reference)
                field.stringValue = entry.name
                field.isEditable = true
                field.selectName(includingExtension: entry.browsable)
                return
            }
            guard let grid, gridPaths.indices.contains(row), let item = grid.item(at: gridPaths[row]) else { return }
            let field = EntryNameField(frame: NSRect(x: 0, y: 11, width: item.view.bounds.width, height: 24))
            field.identifier = .init("rename-overlay")
            field.stringValue = entry.name
            field.isEditable = true
            field.delegate = self
            item.view.addSubview(field)
            editing = (entry, reference)
            field.selectName(includingExtension: entry.browsable)
        }

        func toggleVisible() {
            let all = Set(rows.map(\.id))
            if all.isSubset(of: source.pane.selection) { source.pane.selection.subtract(all) }
            else { source.pane.selection.formUnion(all) }
        }

        @objc func toggleRow(_ sender: NSButton) {
            let row = table?.row(for: sender) ?? sender.tag
            guard rows.indices.contains(row) else { return }
            let id = rows[row].id
            if sender.state == .on { source.pane.selection.insert(id) } else { source.pane.selection.remove(id) }
            activate()
        }

        @objc private func toggleTreeRow(_ sender: NSButton) {
            guard let row = table?.row(for: sender), rows.indices.contains(row), let state = source.treeRows?[rows[row].id] else { return }
            activate()
            source.pane.setTreeExpanded(rows[row], expanded: !state.expanded)
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let identifier = NSUserInterfaceItemIdentifier("file-row")
            let rowView = tableView.makeView(withIdentifier: identifier, owner: nil) as? FileTableRow ?? FileTableRow()
            rowView.identifier = identifier
            rowView.theme = source.theme
            rowView.isAlternate = row % 2 != 0
            return rowView
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            groupHeaders[row] == nil ? 27 : 47
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncing, let table else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
            if ids != source.pane.selection { source.pane.selection = ids }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !syncing, let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
                  let column = DetailColumn(rawValue: key) else { return }
            source.pane.setSort(column: column, ascending: descriptor.ascending)
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard !syncing, let table, table.headerView?.resizedColumn != -1,
                  let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
                  let detail = DetailColumn(rawValue: column.identifier.rawValue) else { return }
            appliedWidths[detail] = column.width
            source.pane.columnWidths[detail] = column.width
            table.columnAutoresizingStyle = .noColumnAutoresizing
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = DetailColumn(rawValue: tableColumn.identifier.rawValue),
                  rows.indices.contains(row) else { return nil }
            let entry = rows[row]
            let id = tableColumn.identifier
            if column == .check {
                let button = (tableView.makeView(withIdentifier: id, owner: nil) as? NSButton)
                    ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleRow))
                button.identifier = id
                button.tag = row
                button.state = source.selection.contains(entry.id) ? .on : .off
                button.contentTintColor = source.theme.palette?.buttonText
                button.setAccessibilityLabel("选择 \(entry.name)")
                return button
            }
            let cell: NSTableCellView
            if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView { cell = reused }
            else {
                cell = column == .name ? FileNameCell() : NSTableCellView()
                cell.identifier = id
                let label = column == .name ? EntryNameField(labelWithString: "") : NSTextField(labelWithString: "")
                label.font = .systemFont(ofSize: 12)
                label.lineBreakMode = .byTruncatingMiddle
                label.translatesAutoresizingMaskIntoConstraints = false
                label.delegate = self
                cell.addSubview(label)
                cell.textField = label
                var left = cell.leadingAnchor
                if column == .name {
                    let icon = NSImageView()
                    icon.translatesAutoresizingMaskIntoConstraints = false
                    icon.imageScaling = .scaleProportionallyUpOrDown
                    cell.addSubview(icon)
                    cell.imageView = icon
                    if let nameCell = cell as? FileNameCell {
                        let disclosure = nameCell.disclosure
                        disclosure.translatesAutoresizingMaskIntoConstraints = false
                        disclosure.isBordered = false
                        disclosure.bezelStyle = .disclosure
                        disclosure.target = self
                        disclosure.action = #selector(toggleTreeRow(_:))
                        cell.addSubview(disclosure)
                        let indent = icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 5)
                        nameCell.indentation = indent
                        NSLayoutConstraint.activate([
                            indent,
                            disclosure.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -2),
                            disclosure.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
                            disclosure.widthAnchor.constraint(equalToConstant: FileNameCell.iconSide),
                            disclosure.heightAnchor.constraint(equalTo: disclosure.widthAnchor)
                        ])
                    }
                    NSLayoutConstraint.activate([
                        icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                        icon.widthAnchor.constraint(equalToConstant: FileNameCell.iconSide),
                        icon.heightAnchor.constraint(equalTo: icon.widthAnchor)
                    ])
                    left = icon.trailingAnchor
                    let group = NSTextField(labelWithString: "")
                    group.identifier = .init("file-group")
                    group.font = .systemFont(ofSize: 10, weight: .semibold)
                    group.textColor = .secondaryLabelColor
                    group.translatesAutoresizingMaskIntoConstraints = false
                    cell.addSubview(group)
                    NSLayoutConstraint.activate([
                        group.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 5),
                        group.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                        group.topAnchor.constraint(equalTo: cell.topAnchor, constant: 2)
                    ])
                }
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: left, constant: 6),
                    label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }
            switch column {
            case .name:
                if let nameCell = cell as? FileNameCell {
                    let state = source.treeRows?[entry.id]
                    nameCell.indentation?.constant = state.map { 7 + FileNameCell.iconSide + 16 * CGFloat(min($0.depth, 24)) } ?? 5
                    let disclosure = nameCell.disclosure
                    disclosure.isHidden = state == nil || !entry.browsable
                    let expanded = state?.expanded == true
                    disclosure.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right",
                                               accessibilityDescription: nil)
                    disclosure.contentTintColor = source.theme.palette?.buttonText
                    disclosure.setAccessibilityLabel("\(expanded ? "折叠" : "展开") \(entry.name)")
                }
                let group = cell.subviews.first { $0.identifier?.rawValue == "file-group" } as? NSTextField
                group?.stringValue = groupHeaders[row] ?? ""
                group?.isHidden = groupHeaders[row] == nil
                cell.textField?.stringValue = entry.displayName(showExtensions: source.extensions)
                cell.imageView?.image = fileIcon(entry)
                cell.textField?.toolTip = [entry.url.path, entry.cloudStatus?.rawValue].compactMap { $0 }.joined(separator: "\n")
                if let status = entry.cloudStatus {
                    cell.textField?.stringValue += " · " + status.rawValue
                }
                cell.alphaValue = source.marked.contains(entry.id) ? 0.45 : 1
            case .type: cell.textField?.stringValue = entry.type
            case .size:
                if source.folderSizesEnabled, entry.browsable, !entry.isLink {
                    let value = FolderSizeCache.shared.value(for: entry.url, observer: self) { [weak self] value in
                        self?.updateFolderSize(value, id: entry.id)
                    }
                    cell.textField?.stringValue = Self.folderSizeLabel(value)
                } else {
                    cell.textField?.stringValue = entry.sizeLabel
                }
            case .modified: cell.textField?.stringValue = entry.modified.map { Self.dateFormatter.string(from: $0) } ?? "—"
            case .fileExtension:
                cell.textField?.stringValue = entry.url.pathExtension.isEmpty ? "—" : entry.url.pathExtension
            case .parent:
                let parent = entry.url.deletingLastPathComponent()
                cell.textField?.stringValue = parent.path == "/" ? "/" : parent.lastPathComponent
                cell.textField?.toolTip = parent.path
            case .location, .path:
                let path = column == .path ? entry.url.path : entry.url.deletingLastPathComponent().path
                cell.textField?.stringValue = path
                cell.textField?.toolTip = path
            case .created, .accessed, .tags, .allocated,
                 .lastOpened, .added, .application, .owner, .group, .permissions, .label, .comment, .version, .summary, .rating:
                let value = detailMetadata(for: entry)?.values[column]
                cell.textField?.stringValue = value ?? "—"
                cell.textField?.toolTip = value
            case .check: break
            }
            return cell
        }

        private func detailMetadata(for entry: FileEntry) -> FileDetailMetadata? {
            if let cached = metadataCache.object(forKey: entry.id as NSString) { return cached }
            let columns = source.visibleColumns.intersection(FileDetailMetadata.columns)
            guard !columns.isEmpty, metadataRequests.insert(entry.id).inserted else { return nil }
            let cancellation = metadataCancellation
            Self.metadataQueue.async { [weak self] in
                guard !cancellation.isCancelled else { return }
                let details = FileDetailMetadata(entry: entry, columns: columns)
                Task { @MainActor in
                    guard let self, !cancellation.isCancelled else { return }
                    self.metadataRequests.remove(entry.id)
                    self.metadataCache.setObject(details, forKey: entry.id as NSString)
                    guard let row = self.rowByID[entry.id], let table = self.table else { return }
                    let indexes = IndexSet(columns.map { table.column(withIdentifier: .init($0.rawValue)) }.filter { $0 >= 0 })
                    table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: indexes)
                }
            }
            return nil
        }

        private func updateFolderSize(_ value: FolderSizeCache.Value, id: String) {
            guard source.folderSizesEnabled, let row = rowByID[id], let table else { return }
            let column = table.column(withIdentifier: .init(DetailColumn.size.rawValue))
            if column >= 0, !table.tableColumns[column].isHidden,
               let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView {
                cell.textField?.stringValue = Self.folderSizeLabel(value)
            }
            if case .measured = value { source.pane.folderSizeDidChange() }
        }

        private static func folderSizeLabel(_ value: FolderSizeCache.Value) -> String {
            switch value {
            case .calculating: "计算中…"
            case .unavailable: "—"
            case .measured(let size):
                (size.incomplete ? "≥ " : "") + ByteCountFormatter.string(fromByteCount: size.bytes, countStyle: .file)
            }
        }

        private static let dateFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            return formatter
        }()

        func numberOfSections(in collectionView: NSCollectionView) -> Int { sectionStarts.count }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            guard sectionStarts.indices.contains(section) else { return 0 }
            let end = sectionStarts.indices.contains(section + 1) ? sectionStarts[section + 1] : rows.count
            return end - sectionStarts[section]
        }

        func collectionView(_ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: String,
                            at indexPath: IndexPath) -> NSView {
            if kind == NSCollectionView.elementKindInterItemGapIndicator {
                return collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: .init("gap"), for: indexPath)
            }
            let header = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: .init("group"), for: indexPath)
            if let header = header as? FileGroupHeader, sectionStarts.indices.contains(indexPath.section) {
                header.label.stringValue = groupHeaders[sectionStarts[indexPath.section]] ?? ""
            }
            return header
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: .init("icon"), for: indexPath) as! IconItem
            guard let row = row(for: indexPath) else { return item }
            let entry = rows[row]
            item.theme = source.theme
            item.reference = entry.id
            item.name.stringValue = entry.displayName(showExtensions: source.extensions)
            let parent = entry.url.deletingLastPathComponent().path
            let detail = [source.search ? parent : nil, entry.cloudStatus?.rawValue].compactMap { $0 }
            item.location.isHidden = detail.isEmpty
            item.location.stringValue = detail.joined(separator: " · ")
            item.view.toolTip = entry.url.path
            item.view.setAccessibilityLabel(([entry.name, entry.type] + detail).joined(separator: "，"))
            item.view.alphaValue = source.marked.contains(entry.id) ? 0.45 : 1
            item.showingThumbnail = false
            item.icon.image = fileIcon(entry)
            item.check.target = self
            item.check.action = #selector(toggleRow)
            item.check.isHidden = !source.checkboxes
            item.check.tag = row
            item.check.setAccessibilityLabel("选择 \(entry.name)")
            item.paint()
            return item
        }

        func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
            guard let item = item as? IconItem, let row = row(for: indexPath) else { return }
            let entry = rows[row]
            guard !entry.isDirectory, !entry.isLink else { return }
            let key = ObjectIdentifier(item)
            cancelThumbnail(for: item)
            pendingThumbnails[key] = PendingThumbnail(item: item, id: entry.id, url: entry.url)
            startThumbnails()
        }

        func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
            guard let item = item as? IconItem else { return }
            cancelThumbnail(for: item)
            startThumbnails()
        }

        private func cancelThumbnail(for item: IconItem) {
            let key = ObjectIdentifier(item)
            pendingThumbnails.removeValue(forKey: key)
            if let request = activeThumbnails.removeValue(forKey: key) {
                QLThumbnailGenerator.shared.cancel(request)
                item.request = nil
            }
        }

        private func startThumbnails() {
            while activeThumbnails.count < 4, let (key, pending) = pendingThumbnails.first {
                pendingThumbnails.removeValue(forKey: key)
                guard let item = pending.item, item.reference == pending.id else { continue }
                let request = QLThumbnailGenerator.Request(fileAt: pending.url, size: NSSize(width: 50, height: 50),
                                                           scale: grid?.window?.backingScaleFactor ?? 1, representationTypes: [.thumbnail])
                item.request = request
                activeThumbnails[key] = request
                QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self, weak item] image, _ in
                    DispatchQueue.main.async {
                        guard let self, self.activeThumbnails[key] === request else { return }
                        self.activeThumbnails.removeValue(forKey: key)
                        if let item, item.request === request {
                            item.request = nil
                            if item.reference == pending.id, let image {
                                item.showingThumbnail = true
                                item.icon.image = image.nsImage
                            }
                        }
                        self.startThumbnails()
                    }
                }
            }
        }

        private static func gridItemSize(search: Bool) -> NSSize {
            search ? NSSize(width: 168, height: 114) : NSSize(width: 108, height: 94)
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { readGridSelection() }
        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { readGridSelection() }

        private func readGridSelection() {
            guard !syncing, let grid else { return }
            source.pane.selection = Set(grid.selectionIndexPaths.compactMap { row(for: $0).map { rows[$0].id } })
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            rows.indices.contains(row) ? FileDragSelection.writer(for: rows[row].url) : nil
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                       willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
            beginStackDrag(rowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].url : nil })
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                       endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            endStackDrag(at: screenPoint, in: tableView.window, operation: operation)
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            let target = destination(row)
            if target?.path != source.pane.directory?.path { tableView.setDropRow(row, dropOperation: .on) }
            else { tableView.setDropRow(-1, dropOperation: .on) }
            return validateDrop(info, target: target)
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool { acceptDrop(info, target: destination(row)) }

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
            row(for: indexPath).map { FileDragSelection.writer(for: rows[$0].url) }
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                            willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
            beginStackDrag(indexPaths.compactMap { row(for: $0).map { rows[$0].url } })
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                            endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
            endStackDrag(at: screenPoint, in: collectionView.window, operation: operation)
        }

        func collectionView(_ collectionView: NSCollectionView, validateDrop info: NSDraggingInfo,
                            proposedIndexPath index: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                            dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
            let target = destination(row(for: index.pointee as IndexPath) ?? -1)
            if target?.path != source.pane.directory?.path { dropOperation.pointee = .on }
            return validateDrop(info, target: target)
        }

        func collectionView(_ collectionView: NSCollectionView, acceptDrop info: NSDraggingInfo,
                            indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
            acceptDrop(info, target: destination(row(for: indexPath) ?? -1))
        }

        private func destination(_ row: Int) -> URL? {
            if rows.indices.contains(row), rows[row].browsable { return rows[row].url }
            return source.pane.directory
        }

        private func beginStackDrag(_ urls: [URL]) {
            let references = urls.map { FileReference($0) }
            FileDragSelection.references = Dictionary(references.map { ($0.location.url.path, $0) },
                                                      uniquingKeysWith: { first, _ in first })
            source.browser.beginStackDrag(references)
        }

        private func endStackDrag(at screenPoint: NSPoint, in window: NSWindow?, operation: NSDragOperation) {
            let browser = source.browser
            defer { FileDragSelection.references.removeAll() }
            // AppKit can finish a drag before the newly revealed SwiftUI destination registers it.
            if operation.isEmpty, let window, NSEvent.pressedMouseButtons & 1 == 0, NSApp.currentEvent?.type != .keyDown {
                let point = window.convertPoint(fromScreen: screenPoint)
                if browser.stackContains(point, in: window), browser.acceptStackDrag() { return }
                if let folder = browser.recentFolder(at: point, in: window), browser.acceptRecentFolderDrop(folder) { return }
            }
            browser.cancelStackDrag()
        }

        private func dragSources(_ info: NSDraggingInfo) -> [URL] {
            info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        }

        private func dragKind(_ urls: [URL], target: URL, info: NSDraggingInfo) -> TransferKind {
            if NSEvent.modifierFlags.contains(.option) || !info.draggingSourceOperationMask.contains(.move) { return .copy }
            if NSEvent.modifierFlags.contains(.command) { return .move }
            return FileOperations.defaultKind(sources: urls, target: target)
        }

        private func validateDrop(_ info: NSDraggingInfo, target: URL?) -> NSDragOperation {
            if info.draggingPasteboard.types?.contains(RemoteDrag.pasteboardType) == true {
                return validateRemoteDrop(info, target: target)
            }
            guard let target, source.browser.canWrite(target) else { clearDrag(); return [] }
            let urls = dragSources(info)
            let kind = dragKind(urls, target: target, info: info)
            guard !urls.isEmpty, urls.allSatisfy({ (try? FileOperations.destinationAllowed(source: $0, directory: target)) != nil }),
                  kind != .move || urls.contains(where: { $0.deletingLastPathComponent().path != target.path }) else {
                clearDrag()
                return []
            }
            let label = "\(kind.title)到 \(target.lastPathComponent.isEmpty ? target.path : target.lastPathComponent)"
            if source.browser.dragMessage != label { source.browser.dragMessage = label }
            return kind == .move ? .move : .copy
        }

        private func acceptDrop(_ info: NSDraggingInfo, target: URL?) -> Bool {
            defer { clearDrag() }
            if info.draggingPasteboard.types?.contains(RemoteDrag.pasteboardType) == true {
                guard let target, let reference = remoteDropTarget, reference.location.url.path == target.path,
                      let kind = remoteDropOperation, source.browser.canWrite(target),
                      let data = info.draggingPasteboard.data(forType: RemoteDrag.pasteboardType),
                      let payload = try? JSONDecoder().decode(RemoteDrag.self, from: data), let entries = payload.entries else { return false }
                guard source.browser.remoteDropIssue(payload, kind: kind) == nil, RemoteDragSession.claim(payload.id) else { return false }
                do {
                    return source.browser.enqueueDownload(entries, from: payload.location, to: try reference.resolve(), kind: kind)
                } catch {
                    showError("无法开始下载", error.localizedDescription)
                    return false
                }
            }
            guard let target, !validateDrop(info, target: target).isEmpty else { return false }
            guard let sources = FileDragSelection.sources(for: info), !sources.isEmpty else { return false }
            let kind = dragKind(sources.map(\.location.url), target: target, info: info)
            source.browser.transfer(sources, to: target, kind: kind)
            return true
        }

        private var remoteDropKind: TransferKind { NSEvent.modifierFlags.contains(.command) ? .move : .copy }

        private func validateRemoteDrop(_ info: NSDraggingInfo, target: URL?) -> NSDragOperation {
            let kind = remoteDropKind
            let issue: String?
            if let target {
                if !source.browser.canWrite(target) { issue = "本机目标只读或无写入权限" }
                else if let payload = RemoteDragSession.current { issue = source.browser.remoteDropIssue(payload, kind: kind) }
                else { issue = "选区已变更，请重新拖动" }
            } else { issue = "请选择可用的本机目录" }
            let label = issue ?? "\(kind == .move ? "移动到本机" : "下载到本机") · \(target?.path ?? "")"
            if source.browser.dragMessage != label { source.browser.dragMessage = label }
            guard issue == nil, let target else {
                remoteDropTarget = nil
                remoteDropOperation = nil
                return []
            }
            if remoteDropTarget?.location.url.path != target.path { remoteDropTarget = FileReference(target, follow: true) }
            remoteDropOperation = kind
            return kind == .move && info.draggingSourceOperationMask.contains(.move) ? .move : .copy
        }

        func clearDrag() {
            remoteDropTarget = nil
            remoteDropOperation = nil
            source.browser.dragMessage = nil
        }
    }
}

private extension NSTextField {
    func removeFromSuperviewIfOverlay() {
        if identifier?.rawValue == "rename-overlay" { removeFromSuperview() }
    }
}
