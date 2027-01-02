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
    static let stackType = "app.tangorai.sugarbarn.stack-drag"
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
    var styleMode = WorkspaceStyle.macOS

    override func drawBackground(inClipRect clipRect: NSRect) {
        guard styleMode == .fluent else { super.drawBackground(inClipRect: clipRect); return }
        backgroundColor.setFill()
        clipRect.fill()
    }

    weak var actions: FileSurface.Coordinator?
    override func becomeFirstResponder() -> Bool {
        actions?.activate()
        return super.becomeFirstResponder()
    }
    override func mouseDown(with event: NSEvent) {
        let row = row(at: convert(event.locationInWindow, from: nil))
        let column = tableColumns.firstIndex { $0.identifier.rawValue == "name" }
        let label = column.flatMap { column in
            row >= 0 ? (view(atColumn: column, row: row, makeIfNecessary: false) as? FileNameCell)?.textField : nil
        }
        actions?.trackRenameClick(event, in: self, row: row, label: label)
        super.mouseDown(with: event)
    }
    override func mouseDragged(with event: NSEvent) {
        actions?.cancelRenameClick()
        super.mouseDragged(with: event)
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

final class FileTableRow: NSTableRowView, SurfaceHoverTarget {
    var theme = AppTheme.standard
    var styleMode = WorkspaceStyle.macOS
    var hovered = false {
        didSet { if oldValue != hovered { needsDisplay = true } }
    }
    // AppKit updates adjacency without invalidating a previously selected row.
    override var isPreviousRowSelected: Bool {
        didSet { if styleMode == .fluent && isSelected && oldValue != isPreviousRowSelected { needsDisplay = true } }
    }
    override var isNextRowSelected: Bool {
        didSet { if styleMode == .fluent && isSelected && oldValue != isNextRowSelected { needsDisplay = true } }
    }

    var isAlternate = false {
        didSet { if oldValue != isAlternate { needsDisplay = true } }
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle {
        styleMode == .macOS && theme == .standard ? super.interiorBackgroundStyle : .normal
    }

    override func drawBackground(in dirtyRect: NSRect) {
        if styleMode == .fluent {
            if hovered && !isSelected {
                (theme.palette?.text ?? .labelColor).withAlphaComponent(0.07).setFill()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
            } else if isAlternate && !isSelected {
                let stripe = theme.palette?.chrome.withAlphaComponent(0.19) ?? NSColor.labelColor.withAlphaComponent(0.025)
                stripe.setFill()
                dirtyRect.fill()
            }
            return
        }
        guard let palette = theme.palette else { super.drawBackground(in: dirtyRect); return }
        if isAlternate {
            palette.chrome.withAlphaComponent(0.36).setFill()
            dirtyRect.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        if styleMode == .fluent {
            let accent = theme.palette?.accent ?? .controlAccentColor
            let tint = theme.palette?.selection ?? accent.withAlphaComponent(0.17)
            tint.withAlphaComponent(tint.alphaComponent * (isEmphasized ? 1 : 0.65)).setFill()
            // Extend joined edges beyond the clip. A partial invalidation must
            // never round the corners of the dirty rectangle itself.
            var rect = bounds.insetBy(dx: 5, dy: 0)
            if isFlipped ? isPreviousRowSelected : isNextRowSelected {
                rect.origin.y -= 4
                rect.size.height += 4
            }
            if isFlipped ? isNextRowSelected : isPreviousRowSelected { rect.size.height += 4 }
            NSGraphicsContext.saveGraphicsState()
            dirtyRect.intersection(bounds).clip()
            let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
            path.fill()
            accent.setFill()
            if !isPreviousRowSelected {
                NSBezierPath(roundedRect: NSRect(x: rect.minX, y: bounds.midY - 7, width: 3, height: 14),
                             xRadius: 1.5, yRadius: 1.5).fill()
            }
            if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
                accent.setStroke()
                path.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()
            return
        }
        guard let palette = theme.palette else { super.drawSelection(in: dirtyRect); return }
        palette.selection.withAlphaComponent(isEmphasized ? 1 : 0.65).setFill()
        dirtyRect.fill()
    }
}

private final class FileNameCell: NSTableCellView {
    static let iconSide: CGFloat = 17

    var indentation: NSLayoutConstraint?
    var cloudTask: Task<Void, Never>?
    private var groupLabel: NSTextField?
    private var disclosure: FileDisclosureButton?
    private var disclosurePresence: DirectoryDisclosure?
    private var disclosureRequest: DirectoryDisclosure.Request?

    func setGroup(_ title: String?) {
        guard let title else { groupLabel?.isHidden = true; return }
        if groupLabel == nil {
            let label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: 10, weight: .semibold)
            label.textColor = .secondaryLabelColor
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                label.topAnchor.constraint(equalTo: topAnchor, constant: 2)
            ])
            groupLabel = label
        }
        groupLabel?.stringValue = title
        groupLabel?.isHidden = false
    }

    func setDisclosure(_ request: DirectoryDisclosure.Request?, target: AnyObject, action: Selector) -> NSButton? {
        guard let request, let icon = imageView else {
            if disclosureRequest != nil {
                disclosureRequest = nil
                disclosurePresence?.observe(nil)
                disclosure?.isHidden = true
            }
            return nil
        }
        if disclosure == nil {
            let button = FileDisclosureButton()
            button.translatesAutoresizingMaskIntoConstraints = false
            button.isBordered = false
            button.bezelStyle = .disclosure
            button.isHidden = true
            addSubview(button)
            NSLayoutConstraint.activate([
                button.trailingAnchor.constraint(equalTo: icon.leadingAnchor, constant: -2),
                button.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: Self.iconSide),
                button.heightAnchor.constraint(equalTo: button.widthAnchor)
            ])
            disclosure = button
            disclosurePresence = DirectoryDisclosure()
            disclosurePresence?.didChange = { [weak button] canExpand in button?.isHidden = !canExpand }
        }
        disclosure?.target = target
        disclosure?.action = action
        disclosureRequest = request
        disclosurePresence?.observe(window == nil ? nil : request)
        return disclosure
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        disclosurePresence?.observe(window == nil ? nil : disclosureRequest)
        if window == nil { cloudTask?.cancel(); cloudTask = nil }
    }
}

final class FileDisclosureButton: NSButton {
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
        let hit = indexPathForItem(at: convert(event.locationInWindow, from: nil))
        let label = hit.flatMap { (item(at: $0) as? IconItem)?.name }
        actions?.trackRenameClick(event, in: self, row: hit.flatMap { actions?.row(for: $0) } ?? -1, label: label)
        super.mouseDown(with: event)
        if event.clickCount == 2, let index = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            if let row = actions?.row(for: index) { actions?.open(row) }
        }
    }
    override func mouseDragged(with event: NSEvent) {
        actions?.cancelRenameClick()
        super.mouseDragged(with: event)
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
    @discardableResult
    func selectName(includingExtension: Bool) -> Bool {
        selectText(nil)
        guard let editor = currentEditor() as? NSTextView else { return false }
        let text = editor.string as NSString
        let ext = includingExtension ? "" : text.pathExtension
        let count = text.length
        editor.setSelectedRange(NSRange(location: 0, length: ext.isEmpty ? count : count - (ext as NSString).length - 1))
        return true
    }
}

class IconItem: NSCollectionViewItem, SurfaceHoverTarget {
    var theme = AppTheme.standard
    var styleMode = WorkspaceStyle.macOS {
        didSet {
            if oldValue != styleMode && isViewLoaded { view.layer?.cornerRadius = styleMode == .fluent ? 4 : 6 }
        }
    }
    var hovered = false {
        didSet { if oldValue != hovered { paint() } }
    }
    var reference: String?
    var request: QLThumbnailGenerator.Request?
    var showingThumbnail = false
    var displayedStatus: CloudFileStatus?
    var cloudTask: Task<Void, Never>?
    let name = NSTextField(wrappingLabelWithString: "")
    let icon = NSImageView()
    private(set) var check: NSButton?
    private var location: NSTextField?
    private var iconSide: CGFloat = 50
    var compact: Bool { false }

    // Flow layout already supplies a fixed item size. Keep the label and icon
    // inside it without rebuilding a constraint graph on every directory swap.
    private final class Content: NSView {
        weak var item: IconItem?
        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            guard let item else { return }
            let check = item.check
            if item.compact {
                check?.frame = NSRect(x: 4, y: bounds.midY - 9, width: 18, height: 18)
                let x: CGFloat = check?.isHidden == false ? 24 : 6
                item.icon.frame = NSRect(x: x, y: bounds.midY - 8, width: 16, height: 16)
                item.name.frame = NSRect(x: x + 21, y: bounds.midY - 8,
                                         width: max(0, bounds.width - x - 25), height: 16)
            } else {
                let side = item.iconSide
                item.icon.frame = NSRect(x: floor((bounds.width - side) / 2), y: 8, width: side, height: side)
                check?.frame = NSRect(x: 4, y: 4, width: 18, height: 18)
                let width = max(0, bounds.width - 6)
                let top = side + 13
                let extra: CGFloat = item.location?.isHidden == false ? 15 : 0
                let height = min(32, max(0, bounds.height - top - extra))
                item.name.frame = NSRect(x: 3, y: top, width: width, height: height)
                item.location?.frame = NSRect(x: 3, y: top + height + 2, width: width, height: 13)
            }
        }
    }

    override func loadView() {
        let content = Content()
        content.item = self
        view = content
        imageView = icon
        textField = name
        view.wantsLayer = true
        view.layer?.cornerRadius = styleMode == .fluent ? 4 : 6
        name.alignment = compact ? .left : .center
        name.font = .systemFont(ofSize: 12)
        name.isSelectable = false
        name.maximumNumberOfLines = compact ? 1 : 2
        name.lineBreakMode = .byTruncatingTail
        icon.imageScaling = .scaleProportionallyUpOrDown
        view.addSubview(icon)
        view.addSubview(name)
    }

    func setIconSize(_ size: CGFloat) {
        guard !compact, iconSide != size else { return }
        iconSide = size
        view.needsLayout = true
    }

    func setLocation(_ detail: String) {
        guard !compact else { return }
        if location == nil, !detail.isEmpty {
            let field = NSTextField(labelWithString: "")
            field.alignment = .center
            field.font = .systemFont(ofSize: 10)
            field.textColor = .secondaryLabelColor
            field.lineBreakMode = .byTruncatingMiddle
            view.addSubview(field)
            location = field
        }
        guard let location, location.stringValue != detail else { return }
        location.stringValue = detail
        location.isHidden = detail.isEmpty
        view.needsLayout = true
    }

    func setCheckboxVisible(_ visible: Bool) {
        if visible, check == nil {
            let button = NSButton(checkboxWithTitle: "", target: nil, action: nil)
            view.addSubview(button)
            check = button
            view.needsLayout = true
        }
        if let check, check.isHidden == visible {
            check.isHidden = !visible
            view.needsLayout = true
        }
    }

    override var isSelected: Bool {
        didSet { if oldValue != isSelected { paint() } }
    }

    func paint() {
        guard isViewLoaded else { return }
        let highlight = theme.palette?.selection ?? NSColor.controlAccentColor.withAlphaComponent(0.22)
        let fluent = styleMode == .fluent
        let layer = view.layer
        if fluent && hovered && !isSelected {
            layer?.backgroundColor = (theme.palette?.text ?? .labelColor).withAlphaComponent(0.07).cgColor
        } else {
            layer?.backgroundColor = isSelected ? highlight.cgColor : nil
        }
        if fluent && isSelected {
            layer?.borderColor = (theme.palette?.accent ?? .controlAccentColor).cgColor
            layer?.borderWidth = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 2 : 1
        } else if layer?.borderColor != nil {
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }
        check?.state = isSelected ? .on : .off
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        hovered = false
        cloudTask?.cancel()
        cloudTask = nil
        reference = nil
        request = nil
        showingThumbnail = false
    }
}

final class CompactListItem: IconItem {
    override var compact: Bool { true }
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
    @Environment(\.workspaceStyle) private var workspaceStyle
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
    var contentRevisions: [String: Int] = [:]
    var attributeRevisions: [String: Int] = [:]
    var rowsRevision = 0
    var rowIndexes: [String: Int] = [:]
    var treeRows: [String: Pane.TreeRow]?
    var showsHiddenFiles = false
    var treeUpdate: Pane.TreeUpdate?
    var rowDifference: Pane.RowDifference?
    var fileIconTheme = FileIconTheme.system
    var fileIconThemeRevision = 0
    var listLayout: FileListLayout = .details
    var thumbnailScale: ThumbnailScale = .two
    var awaitingRows = false

    private func cloudRevision(_ entry: FileEntry) -> Int {
        contentRevisions[entry.id, default: 0] &+ attributeRevisions[entry.id, default: 0]
    }

    private var iconSide: CGFloat { listLayout == .thumbnails ? thumbnailScale.side : 50 }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.contentView.postsBoundsChangedNotifications = true
        if listLayout.usesGrid { context.coordinator.makeGrid(in: scroll) }
        else { context.coordinator.makeTable(in: scroll) }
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
        private struct PendingThumbnail {
            weak var item: IconItem?
            let id: String
            let url: URL
            let cacheKey: NSString
            let side: CGFloat
            let scale: CGFloat
            let revision: Int
            let generation: Int
            let row: Int
        }
        private static let thumbnailCache: NSCache<NSString, NSImage> = {
            let cache = NSCache<NSString, NSImage>()
            cache.totalCostLimit = 96 * 1024 * 1024
            return cache
        }()
        private var pendingThumbnails: [ObjectIdentifier: PendingThumbnail] = [:]
        private var activeThumbnails: [ObjectIdentifier: QLThumbnailGenerator.Request] = [:]
        private var deferredSurface: FileSurface?
        private var gridUpdating = false
        private var waitingForListing = false
        private var restoreFileFocus = false
        private var metadataRequests: Set<String> = []
        private var metadataCancellation = CancellationFlag()
        private var groupHeaders: [Int: String] = [:]
        private var sectionStarts = [0]
        private var groupedGridPaths: [IndexPath] = []
        private var syncing = false
        private var firstDisplayedRevision = -1
        private var bindingVersion = 0
        private let mode: FileSurfaceLayout
        private var editing: (entry: FileEntry, reference: FileReference)?
        private var canceledEdit = false
        private var renameClick: Task<Void, Never>?
        private let hover = SurfaceHover()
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
            mode = FileSurfaceLayout(window: source.pane.viewMode, list: source.listLayout)
        }

        func makeTable(in scroll: NSScrollView) {
            let slideshow = source.listLayout == .slideshow
            let view = FileTable()
            view.actions = self
            view.allowsMultipleSelection = true
            view.allowsEmptySelection = true
            view.usesAlternatingRowBackgroundColors = source.workspaceStyle == .macOS && source.theme == .standard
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
            view.headerView = slideshow ? nil : header
            checkedHeader = slideshow ? nil : header
            for detail in DetailColumn.allCases {
                let column = NSTableColumn(identifier: .init(detail.rawValue))
                column.title = detail.title
                column.minWidth = slideshow && detail == .name ? 80 : detail.minimumWidth
                column.width = appliedWidths[detail] ?? detail.width
                column.isHidden = detail == .check ? !source.checkboxes
                    : detail != .name && (slideshow || !source.visibleColumns.contains(detail))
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
            view.setAccessibilityLabel(slideshow ? "幻灯片文件列表" : source.pane.showsFileTree ? "文件目录树" : "文件详情列表")
            scroll.hasHorizontalScroller = !slideshow
            scroll.documentView = view
            table = view
        }

        func makeGrid(in scroll: NSScrollView) {
            let layout = NSCollectionViewFlowLayout()
            layout.itemSize = gridItemSize(for: source)
            layout.minimumInteritemSpacing = 5
            layout.minimumLineSpacing = 8
            layout.sectionInset = NSEdgeInsets(top: 8, left: 9, bottom: 8, right: 9)
            if source.listLayout == .list {
                layout.scrollDirection = .horizontal
                layout.minimumInteritemSpacing = 0
                layout.minimumLineSpacing = 8
                layout.sectionInset = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
                scroll.hasHorizontalScroller = true
                scroll.hasVerticalScroller = false
            }
            let view = FileGrid()
            view.actions = self
            view.collectionViewLayout = layout
            view.isSelectable = true
            view.allowsMultipleSelection = true
            view.dataSource = self
            view.delegate = self
            view.register(source.listLayout == .list ? CompactListItem.self : IconItem.self, forItemWithIdentifier: .init("icon"))
            view.register(FileGroupHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                          withIdentifier: .init("group"))
            view.register(NSView.self, forSupplementaryViewOfKind: NSCollectionView.elementKindInterItemGapIndicator,
                          withIdentifier: .init("gap"))
            view.registerForDraggedTypes([.fileURL, RemoteDrag.pasteboardType])
            view.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
            view.setDraggingSourceOperationMask(.copy, forLocal: false)
            view.setAccessibilityLabel(source.listLayout == .list ? "文件列表" : source.listLayout == .thumbnails ? "文件缩略图" : "文件图标视图")
            scroll.documentView = view
            grid = view
        }

        func attach(_ scroll: NSScrollView) {
            self.scroll = scroll
            offsetObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                object: scroll.contentView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, !self.syncing, !self.waitingForListing, !self.rows.isEmpty, let scroll = self.scroll else { return }
                        self.hover.clear()
                        self.source.pane.offsets[self.mode] = scroll.contentView.bounds.origin
                        if let table = self.table, self.source.folderSizesEnabled {
                            let range = table.rows(in: table.visibleRect)
                            let visible = range.location == NSNotFound ? [] :
                                (range.location..<NSMaxRange(range)).compactMap { self.rows.indices.contains($0) ? self.rows[$0].id : nil }
                            FolderSizeCache.shared.removeObserver(self, keeping: Set(visible).contains)
                        }
                    }
                }
        }

        func detach() {
            hover.stop()
            if let offsetObserver { NotificationCenter.default.removeObserver(offsetObserver) }
            endBinding()
            scroll = nil
        }

        private func endBinding() {
            bindingVersion += 1
            cancelRenameClick()
            endType(focus: false)
            cancelCloudQueries()
            FolderSizeCache.shared.removeObserver(self)
            metadataCancellation.cancel()
            cancelThumbnails()
            deferredSurface = nil
            if rightClick?.references != nil { source.browser.cancelStackDrag() }
            rightClick = nil
            if remoteDropTarget != nil { clearDrag() }
        }

        private func hideUntilReady() {
            waitingForListing = true
            hover.clear()
            // Otherwise AppKit walks the key view loop as it hides the
            // current first responder. Restore focus only if it is still ours.
            if let window = scroll?.window, let view = responder, window.firstResponder === view {
                restoreFileFocus = window.makeFirstResponder(nil)
            }
            scroll?.isHidden = true
            endBinding()
        }

        func apply(_ next: FileSurface) {
            // SwiftUI can still submit the outgoing view after its tab was deactivated.
            guard next.pane.observing else { return }
            let switching = source.pane !== next.pane
            if editing != nil || gridUpdating {
                // Do not leave the outgoing tab interactive while AppKit finishes its batch.
                if switching && gridUpdating && !waitingForListing { hideUntilReady() }
                deferredSurface = next
                if switching, editing != nil {
                    // End the old editor before its cell is reused. Its delegate
                    // commits to the original pane and applies the deferred view.
                    scroll?.window?.makeFirstResponder(nil)
                }
                return
            }
            // A navigation can publish an empty model while the directory is in
            // flight. Keep the old cells inaccessible and reuse them on arrival.
            if next.awaitingRows, next.entries.isEmpty, switching || requestedOffset != next.scrollRequest {
                deferredSurface = nil
                guard !waitingForListing else { return }
                hideUntilReady()
                DirectoryMetrics.event("Await Directory Rows")
                return
            }
            let resuming = waitingForListing
            if resuming {
                scroll?.isHidden = false
                waitingForListing = false
            }
            let surfaceStage = DirectoryMetrics.begin("Apply Surface", count: next.entries.count)
            defer { DirectoryMetrics.end("Apply Surface", surfaceStage) }
            if switching && !resuming { endBinding() }
            let rebinding = switching || resuming
            if rebinding { firstDisplayedRevision = -1 }
            deferredSurface = nil
            let initial = requestedFocus == -1
            let sizeChanged = source.listLayout == .thumbnails && source.thumbnailScale != next.thumbnailScale
            // Returning from an unfinished navigation can restore the same revision.
            // The hidden surface still needs to restart its cancelled cell work.
            let dataChanged = initial || rebinding || source.rowsRevision != next.rowsRevision
            let groupsChanged = dataChanged || source.grouping != next.grouping
            let appearanceChanged = source.extensions != next.extensions || source.search != next.search
                || source.theme != next.theme
                || source.checkboxes != next.checkboxes || source.marked != next.marked
                || (next.treeRows != nil && source.showsHiddenFiles != next.showsHiddenFiles)
            let changed = groupsChanged || appearanceChanged || sizeChanged
            let refreshSizes = source.folderSizesEnabled != next.folderSizesEnabled
            let metadataColumns = next.visibleColumns.intersection(FileDetailMetadata.columns)
            let refreshMetadata = source.visibleColumns.intersection(FileDetailMetadata.columns) != metadataColumns
            let columnsChanged = source.visibleColumns != next.visibleColumns || source.checkboxes != next.checkboxes
            let old = source
            let keepAnchor = dataChanged && !initial && !rebinding && old.scrollRequest == next.scrollRequest
                && old.revealSelection == next.revealSelection && old.renameRequest == next.renameRequest
            let anchor = keepAnchor ? captureAnchor(in: next) : nil
            source = next
            syncing = true
            defer { syncing = false }
            if !next.folderSizesEnabled { FolderSizeCache.shared.removeObserver(self) }
            if metadataCancellation.isCancelled || refreshMetadata {
                metadataCancellation.cancel()
                metadataCancellation = CancellationFlag()
                metadataRequests.removeAll()
            }
            if changed { hover.clear() }
            if initial || old.workspaceStyle != next.workspaceStyle { configureHover() }
            if initial || old.theme != next.theme || old.workspaceStyle != next.workspaceStyle { applyTheme() }
            if initial || columnsChanged || appliedWidths != next.columnWidths, let table {
                applyColumns(to: table)
            }
            if dataChanged {
                if next.folderSizesEnabled {
                    FolderSizeCache.shared.removeObserver(self, keeping: { next.rowIndexes[$0] != nil })
                }
                rows = next.entries
                rowByID = next.rowIndexes
            }
            if groupsChanged {
                updateGroups()
                if let layout = grid?.collectionViewLayout as? NSCollectionViewFlowLayout {
                    layout.headerReferenceSize = groupHeaders.isEmpty ? .zero :
                        NSSize(width: next.listLayout == .list ? 85 : 10, height: 24)
                }
            }
            if sizeChanged || old.search != next.search, let layout = grid?.collectionViewLayout as? NSCollectionViewFlowLayout {
                layout.itemSize = gridItemSize(for: next)
                layout.invalidateLayout()
            }
            if changed, editing == nil {
                if let table {
                    let updated: Bool
                    if initial || appearanceChanged || columnsChanged || refreshSizes || refreshMetadata {
                        updated = false
                    } else if rebinding || old.scrollRequest != next.scrollRequest {
                        updated = replaceTableDirectory(table, from: old, to: next)
                    } else {
                        updated = applyTreeUpdate(to: table, from: old, to: next) ||
                            applyTableDifference(table, from: old, to: next)
                    }
                    if !updated {
                        DirectoryMetrics.event("Table Reload", count: rows.count)
                        table.reloadData()
                    }
                }
                if let grid, initial || rebinding || appearanceChanged || sizeChanged || !applyGridDifference(grid, from: old, to: next) {
                    cancelThumbnails()
                    DirectoryMetrics.event("Grid Reload", count: rows.count)
                    grid.reloadData()
                }
            }
            if (refreshSizes || refreshMetadata) && !changed, editing == nil { table?.reloadData() }
            if !rebinding, old.attributeRevisions != next.attributeRevisions, !metadataColumns.isEmpty, editing == nil, let table {
                let range = table.rows(in: table.visibleRect)
                if range.location != NSNotFound {
                    let changed = IndexSet((range.location..<NSMaxRange(range)).filter { index in
                        guard rows.indices.contains(index) else { return false }
                        let path = rows[index].id
                        return old.attributeRevisions[path] != next.attributeRevisions[path]
                    })
                    let columns = IndexSet(metadataColumns.map { table.column(withIdentifier: .init($0.rawValue)) }.filter { $0 >= 0 })
                    if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: columns) }
                }
            }
            if !rebinding, old.contentRevisions != next.contentRevisions || old.attributeRevisions != next.attributeRevisions {
                updateVisibleFileVersions(from: old)
            }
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
                    let set = Set(indexes.compactMap { gridPath(for: $0) })
                    if grid.selectionIndexPaths != set { grid.selectionIndexPaths = set }
                }
            }
            if let anchor { restore(anchor) }
            if next.checkboxes, selectionChanged, let column = table?.tableColumn(withIdentifier: .init("check")) {
                let visibleCount = indexes.count
                let title = visibleCount == 0 ? "☐" : visibleCount == rows.count ? "☑" : "⊟"
                let hint = "选择可见项目 · \(visibleCount)/\(rows.count)"
                if column.title != title { column.title = title }
                if column.headerToolTip != hint { column.headerToolTip = hint }
                checkedHeader?.needsDisplay = true
            }
            if old.sort != next.sort || old.sortColumn != next.sortColumn || old.ascending != next.ascending ||
                old.sortsByRecentAccess != next.sortsByRecentAccess || initial {
                let column = next.sortColumn ?? DetailColumn.allCases.first { $0.directorySort == next.sort }
                table?.sortDescriptors = next.sortsByRecentAccess ? [] : column.map {
                    [NSSortDescriptor(key: $0.rawValue, ascending: next.ascending)]
                } ?? []
            }
            if initial || switching {
                requestedRename = next.renameRequest
                requestedReveal = next.revealSelection
            }
            if rebinding || requestedOffset != next.scrollRequest {
                requestedOffset = next.scrollRequest
                let offset = next.pane.offsets[mode]
                if let scroll {
                    let selectedRow = initial || (switching && offset == nil) ? indexes.first : nil
                    DispatchQueue.main.async { [weak self, weak scroll, bindingVersion] in
                        guard let self, !self.waitingForListing, let scroll, self.scroll === scroll,
                              self.bindingVersion == bindingVersion, next.pane.observing,
                              self.requestedOffset == next.scrollRequest else { return }
                        scroll.layoutSubtreeIfNeeded()
                        let clip = scroll.contentView
                        let start = CGPoint(x: -clip.contentInsets.left, y: -clip.contentInsets.top)
                        clip.scroll(to: offset ?? start)
                        scroll.reflectScrolledClipView(clip)
                        if let selectedRow, self.source.rowsRevision == next.rowsRevision,
                           self.source.selection == next.selection {
                            self.scrollTo(selectedRow)
                        }
                    }
                }
            }
            if switching || requestedFocus != next.focusRequest || restoreFileFocus {
                requestedFocus = next.focusRequest
                restoreFileFocus = false
                if next.browser.pane.id == next.pane.id, next.browser.focusTarget == .files {
                    requestFocus(afterLoading: resuming)
                }
            }
            if requestedReveal != next.revealSelection {
                requestedReveal = next.revealSelection
                if let row = indexes.first { scrollTo(row) }
            }
            if requestedRename != next.renameRequest {
                requestedRename = next.renameRequest
                DispatchQueue.main.async { [weak self, bindingVersion] in
                    guard let self, self.bindingVersion == bindingVersion else { return }
                    self.beginRename()
                }
            }
        }

        private struct ScrollAnchor {
            let id: String
            let offset: CGFloat
            let horizontal: Bool
        }

        private func captureAnchor(in next: FileSurface) -> ScrollAnchor? {
            let index: Int
            let top: CGFloat
            let horizontal = grid != nil && source.listLayout == .list
            if let table {
                let row = table.rows(in: table.visibleRect).location
                guard row != NSNotFound, rows.indices.contains(row) else { return nil }
                index = row
                top = table.rect(ofRow: row).minY
            } else if let grid {
                guard let item = grid.indexPathsForVisibleItems().compactMap({ path -> (Int, CGFloat)? in
                    guard let index = row(for: path), let frame = grid.layoutAttributesForItem(at: path)?.frame else { return nil }
                    return (index, horizontal ? frame.minX : frame.minY)
                }).min(by: { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 < $1.1 }) else { return nil }
                index = item.0
                top = item.1
            } else { return nil }
            guard let scroll else { return nil }
            let surviving = rows[index...].first { next.rowIndexes[$0.id] != nil }
                ?? rows[..<index].last { next.rowIndexes[$0.id] != nil }
            let start = horizontal ? scroll.contentView.bounds.minX : scroll.contentView.bounds.minY
            return surviving.map { ScrollAnchor(id: $0.id, offset: start - top, horizontal: horizontal) }
        }

        private func restore(_ anchor: ScrollAnchor) {
            guard let scroll, let row = rowByID[anchor.id] else { return }
            // Fixed-height rows often retain the same position after a small edit.
            if let table, groupHeaders.isEmpty,
               table.rect(ofRow: row).minY + anchor.offset == scroll.contentView.bounds.minY { return }
            scroll.layoutSubtreeIfNeeded()
            let top: CGFloat?
            if let table { top = table.rect(ofRow: row).minY }
            else if let grid, let path = gridPath(for: row), let frame = grid.layoutAttributesForItem(at: path)?.frame {
                top = anchor.horizontal ? frame.minX : frame.minY
            }
            else { top = nil }
            guard let top else { return }
            let clip = scroll.contentView
            var bounds = clip.bounds
            if anchor.horizontal { bounds.origin.x = top + anchor.offset }
            else { bounds.origin.y = top + anchor.offset }
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
            source.pane.offsets[mode] = clip.bounds.origin
        }

        private func validatedDifference(from old: FileSurface, to next: FileSurface, count: Int) -> Pane.RowDifference? {
            guard old.grouping == .none, next.grouping == .none, old.treeRows == nil, next.treeRows == nil,
                  let change = next.rowDifference, change.fromRevision == old.rowsRevision,
                  old.entries.count == count,
                  change.removed.last.map({ $0 < count }) ?? true,
                  change.inserted.last.map({ $0 < next.entries.count }) ?? true,
                  change.updated.last.map({ $0 < next.entries.count }) ?? true,
                  count - change.removed.count + change.inserted.count == next.entries.count else { return nil }
            return change
        }

        private func applyTableDifference(_ table: NSTableView, from old: FileSurface, to next: FileSurface) -> Bool {
            guard let change = validatedDifference(from: old, to: next, count: table.numberOfRows) else { return false }
            if !change.removed.isEmpty || !change.inserted.isEmpty {
                table.beginUpdates()
                if !change.removed.isEmpty { table.removeRows(at: change.removed, withAnimation: []) }
                if !change.inserted.isEmpty { table.insertRows(at: change.inserted, withAnimation: []) }
                table.endUpdates()
                table.enumerateAvailableRowViews { view, index in (view as? FileTableRow)?.isAlternate = index % 2 != 0 }
            }
            if !change.updated.isEmpty {
                table.reloadData(forRowIndexes: change.updated, columnIndexes: IndexSet(integersIn: table.tableColumns.indices))
            }
            DirectoryMetrics.event("Table Difference", count: change.removed.count + change.inserted.count + change.updated.count)
            return true
        }

        private func applyGridDifference(_ grid: NSCollectionView, from old: FileSurface, to next: FileSurface) -> Bool {
            guard grid.numberOfSections == 1, sectionStarts.count == 1,
                  let change = validatedDifference(from: old, to: next, count: grid.numberOfItems(inSection: 0)) else { return false }
            let removed = Set(change.removed.map { IndexPath(item: $0, section: 0) })
            let inserted = Set(change.inserted.map { IndexPath(item: $0, section: 0) })
            let updated = Set(change.updated.map { IndexPath(item: $0, section: 0) })
            if !removed.isEmpty || !inserted.isEmpty {
                gridUpdating = true
                grid.performBatchUpdates {
                    if !removed.isEmpty { grid.deleteItems(at: removed) }
                    if !inserted.isEmpty { grid.insertItems(at: inserted) }
                } completionHandler: { [weak self, weak grid] completed in
                    // AppKit can complete synchronously for an unattached view.
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.gridUpdating = false
                        guard let grid, self.scroll != nil else { return }
                        if self.waitingForListing, let deferred = self.deferredSurface {
                            self.apply(deferred)
                            return
                        }
                        self.syncing = true
                        if completed {
                            if !updated.isEmpty { grid.reloadItems(at: updated) }
                        } else {
                            grid.reloadData()
                        }
                        grid.selectionIndexPaths = Set(self.source.selection.compactMap {
                            self.rowByID[$0].flatMap { self.gridPath(for: $0) }
                        })
                        self.syncing = false
                        if let deferred = self.deferredSurface { self.apply(deferred) }
                        if self.source.pane.renameItem != nil { self.beginRename() }
                    }
                }
            } else if !updated.isEmpty {
                grid.reloadItems(at: updated)
            }
            DirectoryMetrics.event("Grid Difference", count: removed.count + inserted.count + updated.count)
            return true
        }

        // A cached directory replaces the entire data set. Reuse the visible
        // fixed-height rows instead of tearing down every column and its constraints.
        private func replaceTableDirectory(_ table: NSTableView, from old: FileSurface, to next: FileSurface) -> Bool {
            guard old.treeRows == nil, next.treeRows == nil,
                  old.grouping == .none, next.grouping == .none, !old.entries.isEmpty, !next.entries.isEmpty,
                  table.numberOfRows == old.entries.count else { return false }
            if old.entries.count != next.entries.count { table.noteNumberOfRowsChanged() }
            table.enumerateAvailableRowViews { view, row in
                guard self.rows.indices.contains(row) else { return }
                self.rebind(view, row: row)
            }
            DirectoryMetrics.event("Table Directory Replacement", count: next.entries.count)
            return true
        }

        private func rebind(_ view: NSTableRowView, row: Int, nameOnly: Bool = false) {
            for index in 0..<view.numberOfColumns {
                guard let cell = view.view(atColumn: index) as? NSView, let key = cell.identifier?.rawValue,
                      let column = DetailColumn(rawValue: key), !nameOnly || column == .name else { continue }
                if let button = cell as? NSButton, column == .check {
                    configureCheckbox(button, row: row)
                } else if let field = cell as? NSTableCellView {
                    configureCell(field, row: row, column: column)
                }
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
            guard old.grouping == .none, next.grouping == .none else { return false }
            let before = old.entries.count
            let after = next.entries.count
            // For a small expansion, let AppKit move the existing siblings. Otherwise
            // resize the tail and rebind the affected fixed-height rows in place.
            let moveSiblings = (removed.isEmpty != inserted.isEmpty) &&
                abs(before - after) * 2 <= table.rows(in: table.visibleRect).length
            if after > before {
                table.insertRows(at: IndexSet(integersIn: moveSiblings ? inserted : before..<after), withAnimation: [])
            } else if after < before {
                table.removeRows(at: IndexSet(integersIn: moveSiblings ? removed : after..<before), withAnimation: [])
            }
            let end = before == after ? inserted.upperBound : min(before, after)
            table.enumerateAvailableRowViews { view, row in
                if moveSiblings, row > parent {
                    (view as? FileTableRow)?.isAlternate = row % 2 != 0
                    return
                }
                guard row >= parent, row < end else { return }
                self.rebind(view, row: row, nameOnly: row == parent)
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
                    : detail != .name && (source.listLayout == .slideshow || !source.visibleColumns.contains(detail))
                column.width = appliedWidths[detail] ?? detail.width
            }
            if source.listLayout == .slideshow || appliedWidths.isEmpty,
               let name = table.tableColumn(withIdentifier: .init(DetailColumn.name.rawValue)),
               let scroll = table.enclosingScrollView {
                let occupied = table.tableColumns.filter { !$0.isHidden && $0 != name }
                    .reduce(CGFloat.zero) { $0 + $1.width + table.intercellSpacing.width }
                name.width = max(source.listLayout == .slideshow ? name.minWidth : DetailColumn.name.width,
                                 scroll.contentSize.width - occupied - table.intercellSpacing.width)
                table.columnAutoresizingStyle = .reverseSequentialColumnAutoresizingStyle
            }
            table.tile()
        }

        private func configureHover() {
            guard source.workspaceStyle == .fluent else { hover.stop(); return }
            if let table {
                hover.track(table) { [weak table] point in
                    guard let table else { return nil }
                    let row = table.row(at: point)
                    guard row >= 0 else { return nil }
                    return table.rowView(atRow: row, makeIfNecessary: false) as? FileTableRow
                }
            } else if let grid {
                hover.track(grid) { [weak grid] point in
                    guard let grid, let path = grid.indexPathForItem(at: point) else { return nil }
                    return grid.item(at: path) as? IconItem
                }
            }
        }

        private func applyTheme() {
            let palette = source.theme.palette
            scroll?.backgroundColor = palette?.surface ?? .controlBackgroundColor
            table?.backgroundColor = palette?.surface ?? .controlBackgroundColor
            table?.styleMode = source.workspaceStyle
            table?.usesAlternatingRowBackgroundColors = palette == nil && source.workspaceStyle == .macOS
            table?.needsDisplay = true
            table?.enumerateAvailableRowViews { row, _ in
                if let row = row as? FileTableRow {
                    row.theme = self.source.theme
                    row.styleMode = self.source.workspaceStyle
                    // Selected cells otherwise retain the previous style's text contrast.
                    if row.isSelected {
                        for column in 0..<row.numberOfColumns {
                            (row.view(atColumn: column) as? NSTableCellView)?.backgroundStyle = row.interiorBackgroundStyle
                        }
                    }
                    row.needsDisplay = true
                }
            }
            if let grid {
                grid.backgroundColors = [palette?.surface ?? .controlBackgroundColor]
                for case let item as IconItem in grid.visibleItems() {
                    item.theme = source.theme
                    item.styleMode = source.workspaceStyle
                    item.paint()
                }
            }
        }

        private var responder: NSView? { table ?? grid }

        private func updateGroups() {
            groupHeaders = [:]
            sectionStarts = [0]
            groupedGridPaths = []
            guard source.grouping == .type else { return }
            var lastTitle: String?
            for (row, entry) in rows.enumerated() {
                let title = source.grouping.title(for: entry)
                if let title, title != lastTitle {
                    groupHeaders[row] = title
                    if row > 0 { sectionStarts.append(row) }
                }
                lastTitle = title
                if grid != nil {
                    groupedGridPaths.append(IndexPath(item: row - (sectionStarts.last ?? 0), section: sectionStarts.count - 1))
                }
            }
        }

        // The ordinary grid is a single section. Only grouped rows need an
        // index-path array for selection, scrolling and inline rename.
        private func gridPath(for row: Int) -> IndexPath? {
            guard grid != nil, rows.indices.contains(row) else { return nil }
            return groupedGridPaths.isEmpty ? IndexPath(item: row, section: 0) : groupedGridPaths[row]
        }

        func row(for path: IndexPath) -> Int? {
            guard path.count == 2, sectionStarts.indices.contains(path.section) else { return nil }
            let start = sectionStarts[path.section]
            guard path.item >= 0, path.item < rows.count - start else { return nil }
            let row = start + path.item
            guard groupedGridPaths.isEmpty || groupedGridPaths[row] == path else { return nil }
            return row
        }

        private func requestFocus(afterLoading: Bool = false) {
            DispatchQueue.main.async { [weak self, bindingVersion] in
                guard let self, self.bindingVersion == bindingVersion, !self.waitingForListing, let view = self.responder,
                      self.source.browser.pane.id == self.source.pane.id,
                      self.source.browser.focusTarget == .files else { return }
                if afterLoading, view.window?.firstResponder is NSText { return }
                view.window?.makeFirstResponder(view)
            }
        }

        func activate() { source.browser.activate(source.pane) }

        private func scrollTo(_ row: Int) {
            table?.scrollRowToVisible(row)
            if let path = gridPath(for: row) {
                grid?.scrollToItems(at: [path], scrollPosition: source.listLayout == .list ? .nearestHorizontalEdge : .nearestVerticalEdge)
            }
        }

        func open(_ row: Int) {
            guard rows.indices.contains(row) else { return }
            activate()
            source.browser.open([rows[row]])
        }

        @objc private func doubleClicked() { if let table { open(table.clickedRow) } }

        func cancelRenameClick() {
            renameClick?.cancel()
            renameClick = nil
        }

        func trackRenameClick(_ event: NSEvent, in view: NSView, row: Int, label: NSTextField?) {
            cancelRenameClick()
            guard event.clickCount == 1, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  view.window?.firstResponder === view, editing == nil, !gridUpdating,
                  rows.indices.contains(row), let label else { return }
            let entry = rows[row]
            guard source.pane.selection == [entry.id] else { return }
            let point = label.convert(event.locationInWindow, from: nil)
            let width = min(label.bounds.width, ceil(label.attributedStringValue.size().width) + 4)
            let textBounds = NSRect(x: label.alignment == .center ? label.bounds.midX - width / 2 : label.bounds.minX,
                                    y: label.bounds.minY, width: width, height: label.bounds.height)
            guard textBounds.contains(point) else { return }
            let reference = FileReference(entry.url)
            let request = source.pane.renameRequest
            renameClick = Task { [weak self, weak view] in
                // AppKit still sends its double-click action for a selected item.
                do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
                guard let self, let view, let window = view.window, window.isKeyWindow, window.firstResponder === view,
                      NSEvent.pressedMouseButtons == 0, self.editing == nil, !self.gridUpdating,
                      self.source.browser.pane === self.source.pane, self.source.pane.renameRequest == request,
                      self.source.pane.selection == [entry.id], let row = self.rowByID[entry.id],
                      self.rows.indices.contains(row), self.rows[row].id == entry.id,
                      (try? reference.verify(entry.url)) != nil else { return }
                let command = self.source.browser.renameCommand([self.rows[row]], pane: self.source.pane, reference: reference)
                if command.enabled { command.perform() }
            }
        }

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
                    if let path = gridPath(for: index) { grid?.selectionIndexPaths = [path] }
                }
                return source.pane.selected
            }
            return []
        }

        func beginRightClick(_ event: NSEvent, index: Int?) {
            cancelRenameClick()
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
            guard !waitingForListing else { return false }
            cancelRenameClick()
            if event.keyCode == 110 || event.charactersIgnoringModifiers?.unicodeScalars.first?.value == UInt32(NSMenuFunctionKey),
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                showKeyboardMenu()
                return true
            }
            if source.treeRows != nil, let entry = source.pane.selected.first,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                if event.keyCode == 124, entry.browsable, !source.pane.isTreeExpanded(entry) {
                    source.pane.setTreeExpanded(entry, expanded: true)
                    return true
                }
                if event.keyCode == 123 {
                    if source.pane.isTreeExpanded(entry) {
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
            if let deferredSurface { apply(deferredSurface) }
            if source.browser.pane.id == source.pane.id { requestFocus() }
        }

        private func beginRename() {
            guard source.pane.observing, !waitingForListing, !gridUpdating, editing == nil, let reference = source.pane.renameItem,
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
                if !field.selectName(includingExtension: entry.browsable) {
                    editing = nil
                    field.isEditable = false
                    field.stringValue = entry.displayName(showExtensions: source.extensions)
                }
                return
            }
            guard let grid, let path = gridPath(for: row), let item = grid.item(at: path) as? IconItem else { return }
            item.view.layoutSubtreeIfNeeded()
            let frame = item.name.frame
            let field = EntryNameField(frame: NSRect(x: frame.minX, y: frame.midY - 11, width: frame.width, height: 22))
            field.font = item.name.font
            field.alignment = item.name.alignment
            field.identifier = .init("rename-overlay")
            field.stringValue = entry.name
            field.isEditable = true
            field.delegate = self
            item.view.addSubview(field)
            editing = (entry, reference)
            if !field.selectName(includingExtension: entry.browsable) {
                editing = nil
                field.removeFromSuperview()
            }
        }

        func toggleVisible() {
            let all = Set(rows.map(\.id))
            if all.isSubset(of: source.pane.selection) { source.pane.selection.subtract(all) }
            else { source.pane.selection.formUnion(all) }
        }

        @objc func toggleRow(_ sender: NSButton) {
            let row: Int
            if let table { row = table.row(for: sender) }
            else if let item = grid?.visibleItems().compactMap({ $0 as? IconItem }).first(where: { $0.check === sender }),
                    let id = item.reference, let current = rowByID[id] { row = current }
            else { return }
            guard rows.indices.contains(row) else { return }
            let id = rows[row].id
            if sender.state == .on { source.pane.selection.insert(id) } else { source.pane.selection.remove(id) }
            activate()
        }

        @objc private func toggleTreeRow(_ sender: NSButton) {
            guard let row = table?.row(for: sender), rows.indices.contains(row), source.treeRows != nil else { return }
            activate()
            let entry = rows[row]
            source.pane.setTreeExpanded(entry, expanded: !source.pane.isTreeExpanded(entry))
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
            if firstDisplayedRevision != source.rowsRevision {
                firstDisplayedRevision = source.rowsRevision
                DirectoryMetrics.event("Table First Row Displayed", count: rows.count)
            }
            DirectoryMetrics.event("Table Row Displayed", count: rows.count)
        }


        func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
            for index in 0..<rowView.numberOfColumns {
                if let cell = rowView.view(atColumn: index) as? FileNameCell {
                    cell.cloudTask?.cancel()
                    cell.cloudTask = nil
                }
            }
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let identifier = NSUserInterfaceItemIdentifier("file-row")
            let rowView = tableView.makeView(withIdentifier: identifier, owner: nil) as? FileTableRow ?? FileTableRow()
            rowView.identifier = identifier
            rowView.theme = source.theme
            rowView.styleMode = source.workspaceStyle
            rowView.isAlternate = row % 2 != 0
            return rowView
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            groupHeaders[row] == nil ? 27 : 47
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !waitingForListing, !syncing, let table else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
            if ids != source.pane.selection { source.pane.selection = ids }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !syncing, let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
                  let column = DetailColumn(rawValue: key) else { return }
            source.pane.setSort(column: column, ascending: descriptor.ascending, globally: true)
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard source.listLayout != .slideshow else { return }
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
            let id = tableColumn.identifier
            if column == .check {
                let button = (tableView.makeView(withIdentifier: id, owner: nil) as? NSButton)
                    ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleRow))
                button.identifier = id
                configureCheckbox(button, row: row)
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
                    let indent = icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 5)
                    (cell as? FileNameCell)?.indentation = indent
                    NSLayoutConstraint.activate([
                        indent,
                        icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                        icon.widthAnchor.constraint(equalToConstant: FileNameCell.iconSide),
                        icon.heightAnchor.constraint(equalTo: icon.widthAnchor)
                    ])
                    left = icon.trailingAnchor
                }
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: left, constant: 6),
                    label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }
            configureCell(cell, row: row, column: column)
            return cell
        }

        private func configureCheckbox(_ button: NSButton, row: Int) {
            let entry = rows[row]
            button.tag = row
            button.state = source.selection.contains(entry.id) ? .on : .off
            button.contentTintColor = source.theme.palette?.buttonText
            button.setAccessibilityLabel("选择 \(entry.name)")
        }

        private func configureCell(_ cell: NSTableCellView, row: Int, column: DetailColumn) {
            let entry = rows[row]
            switch column {
            case .name:
                if let nameCell = cell as? FileNameCell {
                    let state = source.treeRows?[entry.id]
                    let indent = state.map { 7 + FileNameCell.iconSide + 16 * CGFloat(min($0.depth, 24)) } ?? 5
                    if nameCell.indentation?.constant != indent { nameCell.indentation?.constant = indent }
                    let request = state != nil && entry.browsable
                        ? DirectoryDisclosure.Request(url: entry.url, showHidden: source.showsHiddenFiles) : nil
                    if let disclosure = nameCell.setDisclosure(request, target: self, action: #selector(toggleTreeRow(_:))) {
                        let expanded = state?.expanded == true
                        disclosure.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right",
                                                   accessibilityDescription: nil)
                        disclosure.contentTintColor = source.theme.palette?.buttonText
                        disclosure.setAccessibilityLabel("\(expanded ? "折叠" : "展开") \(entry.name)")
                    }
                    nameCell.setGroup(groupHeaders[row])
                }
                let name = entry.displayName(showExtensions: source.extensions)
                cell.textField?.stringValue = name
                cell.imageView?.image = fileIcon(entry)
                cell.textField?.toolTip = entry.url.path
                if let nameCell = cell as? FileNameCell { updateCloudName(nameCell, entry: entry, name: name) }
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
                let value = detailMetadata(for: entry)?[column]?.value
                cell.textField?.stringValue = value ?? "—"
                cell.textField?.toolTip = value
            case .check: break
            }
        }

        private func detailMetadata(for entry: FileEntry) -> [DetailColumn: FileDetailCache.Field]? {
            let columns = source.visibleColumns.intersection(FileDetailMetadata.columns)
            guard !columns.isEmpty else { return nil }
            source.pane.noteVisibleAttributes(entry.id)
            if let fields = FileDetailCache.shared.cached(entry, columns: columns) { return fields }
            let revision = source.attributeRevisions[entry.id, default: 0]
            let request = "\(entry.id)|\(revision)|\(entry.modified?.timeIntervalSinceReferenceDate ?? 0)|\(entry.size)"
            guard metadataRequests.insert(request).inserted else { return nil }
            let cancellation = metadataCancellation
            Self.metadataQueue.async { [weak self] in
                guard !cancellation.isCancelled else { return }
                let details = FileDetailCache.shared.fields(entry, columns: columns, cancel: cancellation)
                Task { @MainActor in
                    guard let self, !cancellation.isCancelled else { return }
                    self.metadataRequests.remove(request)
                    guard !self.waitingForListing, !details.isEmpty, let row = self.rowByID[entry.id], self.rows[row] == entry, let table = self.table,
                          self.source.attributeRevisions[entry.id, default: 0] == revision,
                          table.visibleRect.intersects(table.rect(ofRow: row)) else { return }
                    let indexes = IndexSet(columns.map { table.column(withIdentifier: .init($0.rawValue)) }.filter { $0 >= 0 })
                    table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: indexes)
                }
            }
            return nil
        }

        private func updateFolderSize(_ value: FolderSizeCache.Value, id: String) {
            guard !waitingForListing, source.folderSizesEnabled, let row = rowByID[id], let table else { return }
            let column = table.column(withIdentifier: .init(DetailColumn.size.rawValue))
            if column >= 0, !table.tableColumns[column].isHidden,
               let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView {
                cell.textField?.stringValue = Self.folderSizeLabel(value)
            }
            source.pane.folderSizeDidChange()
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
            item.styleMode = source.workspaceStyle
            item.setIconSize(source.iconSide)
            item.reference = entry.id
            item.name.stringValue = entry.displayName(showExtensions: source.extensions)
            let detail = [source.search ? entry.url.deletingLastPathComponent().path : nil,
                          entry.cloudStatus?.rawValue].compactMap { $0 }
            item.setLocation(detail.joined(separator: " · "))
            item.displayedStatus = entry.cloudStatus
            item.view.toolTip = entry.cloudStatus.map { entry.id + "\n" + $0.rawValue } ?? entry.id
            item.view.setAccessibilityLabel(([entry.name, entry.type] + detail).joined(separator: "，"))
            item.view.alphaValue = source.marked.contains(entry.id) ? 0.45 : 1
            item.showingThumbnail = false
            item.icon.image = fileIcon(entry)
            item.setCheckboxVisible(source.checkboxes)
            if source.checkboxes, let check = item.check {
                check.target = self
                check.action = #selector(toggleRow)
                check.setAccessibilityLabel("选择 \(entry.name)")
            }
            item.paint()
            return item
        }

        func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
            guard let item = item as? IconItem, let row = row(for: indexPath) else { return }
            if firstDisplayedRevision != source.rowsRevision {
                firstDisplayedRevision = source.rowsRevision
                DirectoryMetrics.event("Grid First Row Displayed", count: rows.count)
            }
            let entry = rows[row]
            item.cloudTask?.cancel()
            let revision = source.cloudRevision(entry)
            let generation = CloudStatusCache.shared.generation(for: entry.id)
            item.cloudTask = Task { @MainActor [weak self, weak item] in
                let lookup = await CloudStatusCache.shared.lookup(for: entry, revision: revision)
                let status = lookup.status
                guard !Task.isCancelled, let self, let item, item.reference == entry.id,
                      let index = self.rowByID[entry.id], self.rows[index] == entry,
                      self.source.cloudRevision(entry) == revision,
                      CloudStatusCache.shared.generation(for: entry.id) == generation else { return }
                if status != item.displayedStatus {
                    item.displayedStatus = status
                    let detail = [self.source.search ? entry.url.deletingLastPathComponent().path : nil,
                                  status?.rawValue].compactMap { $0 }
                    item.setLocation(detail.joined(separator: " · "))
                    item.view.setAccessibilityLabel(([entry.name, entry.type] + detail).joined(separator: "，"))
                    item.view.toolTip = [entry.id, status?.rawValue].compactMap { $0 }.joined(separator: "\n")
                }
                guard case .available = lookup, self.source.listLayout != .list, !entry.isDirectory, !entry.isLink else { return }
                switch status {
                case .placeholder, .downloading, .failed: return
                case nil where CloudLocations.contains(entry.url): return
                default: break
                }
                let identity = await Task.detached(priority: .utility) { try? FileIdentity(entry.url) }.value
                guard !Task.isCancelled, let identity, item.reference == entry.id,
                      let current = self.rowByID[entry.id], self.rows[current] == entry,
                      self.source.cloudRevision(entry) == revision,
                      CloudStatusCache.shared.generation(for: entry.id) == generation else { return }
                self.requestThumbnail(for: item, entry: entry, identity: identity, generation: generation)
            }
            DirectoryMetrics.event("Grid Row Displayed", count: rows.count)
        }

        private func requestThumbnail(for item: IconItem, entry: FileEntry, identity: FileIdentity, generation: Int) {
            guard source.listLayout != .list, !entry.isDirectory, !entry.isLink, !identity.symbolicLink, !identity.directory,
                  !item.showingThumbnail, !waitingForListing, let row = rowByID[entry.id] else { return }
            let key = ObjectIdentifier(item)
            cancelThumbnail(for: item)
            let scale = grid?.window?.backingScaleFactor ?? 1
            let side = source.iconSide
            let revision = source.contentRevisions[entry.id, default: 0]
            let object = "\(identity.device):\(identity.inode):\(identity.birthSeconds):\(identity.birthNanos)"
            let modified = "\(identity.modifiedSeconds):\(identity.modifiedNanos)"
            let cacheKey = "\(entry.id)|\(object)|\(modified)|\(identity.size)|\(generation)|\(side)|\(scale)" as NSString
            if let cached = Self.thumbnailCache.object(forKey: cacheKey) {
                DirectoryMetrics.event("Thumbnail Cache Hit")
                item.showingThumbnail = true
                item.icon.image = cached
                return
            }
            pendingThumbnails[key] = PendingThumbnail(item: item, id: entry.id, url: entry.url, cacheKey: cacheKey,
                                                      side: side, scale: scale, revision: revision, generation: generation, row: row)
            startThumbnails()
        }

        func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
            guard let item = item as? IconItem else { return }
            item.cloudTask?.cancel()
            item.cloudTask = nil
            cancelThumbnail(for: item)
            startThumbnails()
        }

        private func updateCloudName(_ cell: FileNameCell, entry: FileEntry, name: String) {
            cell.cloudTask?.cancel()
            let revision = source.cloudRevision(entry)
            cell.cloudTask = Task { @MainActor [weak self, weak cell] in
                while !Task.isCancelled {
                    let status = await CloudStatusCache.shared.status(for: entry, revision: revision)
                    guard !Task.isCancelled, let self, let cell, let table = self.table,
                          let index = self.rowByID[entry.id], self.rows[index] == entry, self.source.cloudRevision(entry) == revision,
                          table.row(for: cell) == index, table.visibleRect.intersects(table.rect(ofRow: index)),
                          cell.textField?.currentEditor() == nil else { return }
                    let title = status.map { name + " · " + $0.rawValue } ?? name
                    let hint = status.map { entry.id + "\n" + $0.rawValue } ?? entry.id
                    if cell.textField?.stringValue != title { cell.textField?.stringValue = title }
                    if cell.textField?.toolTip != hint { cell.textField?.toolTip = hint }
                    guard let status else { return }
                    do { try await Task.sleep(for: status == .downloading ? .seconds(2) : .seconds(10)) }
                    catch { return }
                }
            }
        }

        private func updateVisibleFileVersions(from old: FileSurface) {
            func didChange(_ entry: FileEntry) -> Bool { old.cloudRevision(entry) != source.cloudRevision(entry) }
            if let table, let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == DetailColumn.name.rawValue }) {
                table.enumerateAvailableRowViews { _, index in
                    guard self.rows.indices.contains(index) else { return }
                    let entry = self.rows[index]
                    guard didChange(entry), let cell = table.view(atColumn: column, row: index, makeIfNecessary: false) as? FileNameCell
                    else { return }
                    IconCache.invalidate(path: entry.id)
                    cell.imageView?.image = self.fileIcon(entry)
                    self.updateCloudName(cell, entry: entry, name: entry.displayName(showExtensions: self.source.extensions))
                }
            }
            for case let item as IconItem in grid?.visibleItems() ?? [] {
                guard let path = item.reference, let row = rowByID[path], didChange(rows[row]), let grid,
                      let indexPath = gridPath(for: row) else { continue }
                if old.contentRevisions[path] != source.contentRevisions[path] {
                    cancelThumbnail(for: item)
                    IconCache.invalidate(path: path)
                    item.showingThumbnail = false
                    item.icon.image = fileIcon(rows[row])
                }
                collectionView(grid, willDisplay: item, forRepresentedObjectAt: indexPath)
            }
        }

        private func cancelCloudQueries() {
            table?.enumerateAvailableRowViews { rowView, _ in
                for index in 0..<rowView.numberOfColumns {
                    (rowView.view(atColumn: index) as? FileNameCell)?.cloudTask?.cancel()
                }
            }
            for case let item as IconItem in grid?.visibleItems() ?? [] { item.cloudTask?.cancel() }
        }

        private func cancelThumbnails() {
            pendingThumbnails.removeAll()
            for request in activeThumbnails.values { QLThumbnailGenerator.shared.cancel(request) }
            activeThumbnails.removeAll()
        }

        private func cancelThumbnail(for item: IconItem) {
            let key = ObjectIdentifier(item)
            pendingThumbnails.removeValue(forKey: key)
            if let request = activeThumbnails.removeValue(forKey: key) {
                QLThumbnailGenerator.shared.cancel(request)
                item.request = nil
            }
        }

        // Let small previews fill the visible grid without increasing the
        // number of large images being decoded at the same time.
        static func thumbnailLimit(side: CGFloat, scale: CGFloat) -> Int {
            side * scale <= 200 ? 8 : 4
        }

        private func startThumbnails() {
            guard !waitingForListing, !pendingThumbnails.isEmpty else { return }
            let limit = Self.thumbnailLimit(side: source.iconSide, scale: grid?.window?.backingScaleFactor ?? 1)
            while activeThumbnails.count < limit,
                  let (key, pending) = pendingThumbnails.min(by: { $0.value.row < $1.value.row }) {
                pendingThumbnails.removeValue(forKey: key)
                guard let item = pending.item, item.reference == pending.id,
                      CloudStatusCache.shared.generation(for: pending.id) == pending.generation,
                      source.contentRevisions[pending.id, default: 0] == pending.revision else { continue }
                let side = pending.side
                let scale = pending.scale
                let request = QLThumbnailGenerator.Request(fileAt: pending.url, size: NSSize(width: side, height: side),
                                                           scale: scale, representationTypes: [.thumbnail])
                item.request = request
                activeThumbnails[key] = request
                DirectoryMetrics.event("Thumbnail Requested", count: activeThumbnails.count)
                QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self, weak item] image, _ in
                    DispatchQueue.main.async {
                        guard let self, self.activeThumbnails[key] === request else { return }
                        self.activeThumbnails.removeValue(forKey: key)
                        if let item, item.request === request {
                            item.request = nil
                            if item.reference == pending.id, CloudStatusCache.shared.generation(for: pending.id) == pending.generation,
                               self.source.contentRevisions[pending.id, default: 0] == pending.revision, let image {
                                item.showingThumbnail = true
                                let thumbnail = image.nsImage
                                item.icon.image = thumbnail
                                DirectoryMetrics.event("Thumbnail Applied")
                                Self.thumbnailCache.setObject(thumbnail, forKey: pending.cacheKey,
                                                              cost: Int(side * scale * side * scale * 4))
                            }
                        }
                        self.startThumbnails()
                    }
                }
            }
        }

        private func gridItemSize(for surface: FileSurface) -> NSSize {
            if surface.listLayout == .list { return NSSize(width: 218, height: 26) }
            let base = surface.search ? NSSize(width: 168, height: 114) : NSSize(width: 108, height: 94)
            let side = surface.iconSide
            return NSSize(width: max(base.width, side + 28), height: base.height + side - 50)
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { readGridSelection() }
        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { readGridSelection() }

        private func readGridSelection() {
            guard !waitingForListing, !syncing, !gridUpdating, let grid else { return }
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
            cancelRenameClick()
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
