import AppKit
import FileCore
import SwiftUI

/// The sidebar and dual browse share the same reusable cells. The outline
/// owns expansion state, and focus and selection follow paths across edits.
struct FolderTreeTable: NSViewRepresentable {
    static let rowHeight: CGFloat = 22

    let browser: Browser
    let pane: Pane?
    let tree: FolderTreeState
    let rows: [FolderTree.Row]
    let revision: Int?
    let selectedPath: String?
    let revealPath: String?
    let showsRoot: Bool
    let hidden: Bool
    let icons: FileIconTheme
    let iconRevision: Int
    @Environment(\.appTheme) private var theme
    @Environment(\.workspaceStyle) private var workspaceStyle
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> NSView {
        let table = Table()
        // The sidebar already has a scroll view shared by all its sections.
        guard pane != nil else { return table }
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ view: NSView, context: Context) {
        let table = (view as? NSScrollView)?.documentView ?? view
        (table as? Table)?.apply(self, theme: theme, light: colorScheme == .light)
    }

    final class Table: NSTableView, NSTableViewDataSource, NSTableViewDelegate {
        private var source: FolderTreeTable?
        private var theme = AppTheme.standard
        private var light = true
        private let hover = SurfaceHover()

        init() {
            super.init(frame: .zero)
            headerView = nil
            style = .plain
            backgroundColor = .clear
            selectionHighlightStyle = .none
            intercellSpacing = .zero
            rowHeight = FolderTreeTable.rowHeight
            columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
            let column = NSTableColumn(identifier: .init("folder"))
            column.minWidth = 0
            column.resizingMask = .autoresizingMask
            addTableColumn(column)
            delegate = self
            dataSource = self
            target = self
            action = #selector(clicked)
            doubleAction = #selector(doubleClicked)
            registerForDraggedTypes([.fileURL])
            setDraggingSourceOperationMask([.copy, .move], forLocal: true)
            setDraggingSourceOperationMask(.copy, forLocal: false)
            setAccessibilityLabel("文件夹树")
        }

        required init?(coder: NSCoder) { fatalError() }

        func apply(_ next: FolderTreeTable, theme: AppTheme, light: Bool) {
            let old = source
            let switching = old?.pane !== next.pane
            let focused = !switching && window?.firstResponder === self && old?.selectedPath == next.selectedPath
                ? item(selectedRow)?.id : nil
            source = next
            if old?.workspaceStyle != next.workspaceStyle {
                if next.workspaceStyle == .fluent {
                    hover.track(self) { [weak self] point in
                        guard let self else { return nil }
                        let index = self.row(at: point)
                        guard index >= 0 else { return nil }
                        return self.view(atColumn: 0, row: index, makeIfNecessary: false) as? Cell
                    }
                } else {
                    hover.stop()
                }
            }
            let restyle = old?.showsRoot != next.showsRoot || old?.hidden != next.hidden ||
                old?.icons != next.icons || old?.iconRevision != next.iconRevision ||
                self.theme != theme || self.light != light || old?.workspaceStyle != next.workspaceStyle
            let reload = restyle || old?.tree !== next.tree || old?.revision != next.revision ||
                old?.rows.count != next.rows.count || old?.rows.first?.kind != next.rows.first?.kind
            // A restored branch can publish its rows after the reveal request.
            let needsReveal = switching || old?.revealPath != next.revealPath ||
                old?.selectedPath != next.selectedPath || (reload && selectedRow == -1)
            self.theme = theme
            self.light = light
            if reload {
                hover.clear()
                if let old, old.tree === next.tree, numberOfRows == old.rows.count,
                   abs(old.rows.count - next.rows.count) <= 512 {
                    updateVisibleCells(from: old, to: next, restyle: restyle)
                } else {
                    reloadData()
                }
            }
            if reload || switching || old?.selectedPath != next.selectedPath {
                let index = focused.flatMap { id in next.rows.firstIndex { $0.id == id } } ?? next.selectedPath.flatMap { path in
                    next.rows.firstIndex { $0.kind == .folder && $0.folder.url.path == path }
                }
                if let index {
                    if selectedRow != index { selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false) }
                } else if selectedRow != -1 { deselectAll(nil) }
                if !reload {
                    enumerateAvailableRowViews { view, row in
                        guard next.rows.indices.contains(row) else { return }
                        let item = next.rows[row]
                        (view.view(atColumn: 0) as? Cell)?.setCurrent(item.kind == .folder && item.folder.url.path == next.selectedPath)
                    }
                }
            }
            if needsReveal, let path = next.revealPath, path == next.selectedPath,
               let row = next.rows.firstIndex(where: { $0.kind == .folder && $0.folder.url.path == path }) {
                scrollRowToVisible(row)
            }
        }

        private func updateVisibleCells(from old: FolderTreeTable, to next: FolderTreeTable, restyle: Bool) {
            let before = old.rows.count
            let after = next.rows.count
            if after > before {
                insertRows(at: IndexSet(integersIn: before..<after), withAnimation: [])
            } else if after < before {
                removeRows(at: IndexSet(integersIn: after..<before), withAnimation: [])
            }
            var special = IndexSet()
            enumerateAvailableRowViews { view, row in
                guard row >= 0, row < min(before, after) else { return }
                let item = next.rows[row]
                switch item.kind {
                case .folder, .hiddenRoot:
                    if let cell = view.view(atColumn: 0) as? Cell {
                        if !restyle, old.rows[row] == item,
                           cell.expanded == next.tree.outline.isExpanded(item.folder.url.path) {
                            if old.selectedPath != next.selectedPath {
                                cell.setCurrent(item.kind == .folder && item.folder.url.path == next.selectedPath)
                            }
                            return
                        }
                        cell.configure(item, source: next, theme: self.theme, light: self.light)
                    } else { special.insert(row) }
                case .loading, .error: special.insert(row)
                }
            }
            if !special.isEmpty {
                reloadData(forRowIndexes: special, columnIndexes: IndexSet(integer: 0))
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { source?.rows.count ?? 0 }

        private func item(_ index: Int) -> FolderTree.Row? {
            guard let source, source.rows.indices.contains(index) else { return nil }
            return source.rows[index]
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let source, let item = item(row) else { return nil }
            switch item.kind {
            case .loading:
                let spinner = NSProgressIndicator()
                spinner.style = .spinning
                spinner.controlSize = .small
                spinner.startAnimation(nil)
                return spinner
            case .error(let message):
                let button = NSButton(title: "选择位置授权…", target: self, action: #selector(grant))
                button.isBordered = false
                button.toolTip = message
                return button
            case .hiddenRoot, .folder: break
            }
            let id = NSUserInterfaceItemIdentifier("folder-cell")
            let cell = makeView(withIdentifier: id, owner: self) as? Cell ?? Cell(frame: .zero)
            cell.identifier = id
            cell.configure(item, source: source, theme: theme, light: light)
            cell.focused = window?.firstResponder === self && selectedRow == row
            return cell
        }

        override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
            if responder is FileDisclosureButton { return true }
            return super.validateProposedFirstResponder(responder, for: event)
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            showFocus(true)
            return true
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            showFocus(false)
            return true
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            showFocus(window?.firstResponder === self)
        }

        private func showFocus(_ show: Bool) {
            enumerateAvailableRowViews { row, index in
                (row.view(atColumn: 0) as? Cell)?.focused = show && index == self.selectedRow
            }
        }

        @objc private func grant() {
            guard let source else { return }
            if let pane = source.pane { source.browser.activate(pane) }
            source.browser.grantLocation()
        }

        @objc private func clicked() { navigate(clickedRow, asRoot: false) }
        @objc private func doubleClicked() { navigate(clickedRow, asRoot: true) }

        private func navigate(_ row: Int, asRoot: Bool) {
            guard let source, let item = item(row) else { return }
            let url = item.folder.url
            let parent = item.kind == .hiddenRoot
            guard item.kind == .folder || (parent && asRoot && url.path != "/") else { return }
            guard let pane = source.pane else {
                if !asRoot { source.browser.go(url, startsBrowseRoot: true) }
                return
            }
            source.browser.activate(pane)
            if asRoot || source.selectedPath != url.path || pane.hasSearch {
                source.browser.navigate(LocationReference(parent ? url.deletingLastPathComponent() : url),
                                        in: pane, focusFiles: false, startsBrowseRoot: asRoot)
            }
        }

        private func menu(at row: Int) -> NSMenu? {
            guard let source, let item = item(row), item.kind == .folder else { return nil }
            if let pane = source.pane { source.browser.activate(pane) }
            return source.browser.configuredMenu(.directory, defaults: source.browser.directoryNodeCommands(item.folder.url, in: source.pane ?? source.browser.pane))
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            menu(at: row(at: convert(event.locationInWindow, from: nil)))
        }

        override func keyDown(with event: NSEvent) {
            if let key = ShortcutBinding(event: event), let source, let item = item(selectedRow) {
                let settings = source.browser.settings
                let shortcut = settings.shortcuts?.first { $0.key.hasPrefix("context.") && $0.value == key }
                if shortcut != nil || settings.matchesShortcut(key, action: "contextMenu") ||
                    (key.modifiers == 0 && event.charactersIgnoringModifiers?.unicodeScalars.first?.value == UInt32(NSMenuFunctionKey)) {
                    if let popup = menu(at: selectedRow) {
                        if let shortcut {
                            _ = KeyboardContextMenu.perform(String(shortcut.key.dropFirst("context.".count)), in: popup)
                        } else {
                            popup.popUpContextMenu(at: NSPoint(x: 5, y: rect(ofRow: selectedRow).maxY), in: self)
                        }
                        return
                    }
                }
                if key.modifiers == 0 {
                    switch key.key {
                    case "return", "space": navigate(selectedRow, asRoot: item.kind == .hiddenRoot); return
                    case "left", "right":
                        (view(atColumn: 0, row: selectedRow, makeIfNecessary: true) as? Cell)?.expand(key.key == "right")
                        return
                    default: break
                    }
                }
            }
            super.keyDown(with: event)
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard let item = item(row), item.kind == .folder else { return nil }
            return item.folder.url as NSURL
        }

        private func drop(_ info: NSDraggingInfo, at row: Int, perform: Bool) -> NSDragOperation {
            guard let source, let item = item(row), item.kind == .folder else { return [] }
            let url = item.folder.url
            guard source.browser.canWrite(url) else { return [] }
            let copy = NSEvent.modifierFlags.contains(.option) || !info.draggingSourceOperationMask.contains(.move)
            if !perform { return copy ? .copy : .move }
            guard let files = FileDragSelection.sources(for: info), !files.isEmpty else { return [] }
            let urls = files.map { $0.location.url }
            guard urls.allSatisfy({ (try? FileOperations.destinationAllowed(source: $0, directory: url)) != nil }) else { return [] }
            let kind = copy ? .copy : FileOperations.defaultKind(sources: urls, target: url)
            source.browser.transfer(files, to: url, kind: kind)
            return kind == .copy ? .copy : .move
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            let target = self.row(at: convert(info.draggingLocation, from: nil))
            let operation = drop(info, at: target, perform: false)
            if !operation.isEmpty { setDropRow(target, dropOperation: .on) }
            return operation
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool {
            dropOperation == .on && !drop(info, at: row, perform: true).isEmpty
        }
    }

    final class Cell: NSTableCellView, SurfaceHoverTarget {
        private var marker: NSColor?
        var hovered = false {
            didSet { if oldValue != hovered { needsDisplay = true } }
        }
        private let arrow = FileDisclosureButton()
        private let disclosure = DirectoryDisclosure()
        private var request: DirectoryDisclosure.Request?
        private weak var tree: FolderTreeState?
        private var indent: CGFloat = 0
        private var current = false
        private var highlight = NSColor.clear
        private var badge: NSImageView?
        private(set) var expanded = false
        var focused = false {
            didSet { if oldValue != focused { needsDisplay = true } }
        }

        override init(frame: NSRect) {
            super.init(frame: frame)
            let icon = NSImageView()
            icon.imageScaling = .scaleProportionallyUpOrDown
            let label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            addSubview(icon)
            addSubview(label)
            imageView = icon
            textField = label
            arrow.isBordered = false
            arrow.bezelStyle = .disclosure
            arrow.target = self
            arrow.action = #selector(toggle)
            arrow.isHidden = true
            addSubview(arrow)
            disclosure.didChange = { [weak arrow] canExpand in arrow?.isHidden = !canExpand }
        }

        required init?(coder: NSCoder) { fatalError() }

        func configure(_ item: FolderTree.Row, source: FolderTreeTable, theme: AppTheme, light: Bool) {
            let folder = item.folder
            let url = folder.url
            let parent = item.kind == .hiddenRoot
            let root = item.depth == 0 && source.showsRoot
            let name = parent ? ".." : folder.title ?? (url.path == "/" ? "/" : url.lastPathComponent)
            tree = source.tree
            indent = 6 + 16 * CGFloat(item.depth)
            textField?.stringValue = name
            textField?.setAccessibilityLabel(parent ? "上级目录" : name)
            textField?.textColor = theme.palette?.text ?? .labelColor
            toolTip = parent ? "上级目录 · " + url.deletingLastPathComponent().path : url.path
            badge?.isHidden = true
            if parent {
                imageView?.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "上级目录")
            } else {
                let aliases = NavigationFolderIcon.aliases(for: folder.symbol)
                let specific = root ? IconCache.navigationFolder(path: url.path, aliases: aliases, theme: source.icons, light: light) : nil
                imageView?.image = specific ?? IconCache.genericFolder(theme: source.icons, light: light)
                if root, specific == nil, let symbol = folder.symbol {
                    let badge = self.badge ?? NSImageView()
                    if self.badge == nil {
                        badge.wantsLayer = true
                        badge.layer?.cornerRadius = 4.5
                        badge.setAccessibilityElement(false)
                        addSubview(badge)
                        self.badge = badge
                    }
                    badge.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                        .withSymbolConfiguration(.init(pointSize: 6, weight: .semibold))
                    badge.contentTintColor = NSColor(theme.buttonColor)
                    badge.layer?.backgroundColor = NSColor(theme.surfaceColor).cgColor
                    badge.isHidden = false
                }
            }
            expanded = source.tree.outline.isExpanded(url.path)
            arrow.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
            arrow.contentTintColor = theme.palette?.secondaryText ?? .tertiaryLabelColor
            arrow.setAccessibilityLabel("\(expanded ? "折叠" : "展开") \(name)")
            request = parent ? nil : DirectoryDisclosure.Request(url: url, showHidden: source.hidden, foldersOnly: true, watchRoot: root)
            disclosure.observe(window == nil ? nil : request)
            highlight = NSColor(theme.selectionColor())
            marker = source.workspaceStyle == .fluent ? (theme.palette?.accent ?? .controlAccentColor) : nil
            setCurrent(!parent && source.selectedPath == url.path)
            needsDisplay = true
            needsLayout = true
        }

        func setCurrent(_ selected: Bool) {
            guard current != selected else { return }
            current = selected
            needsDisplay = true
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { hovered = false }
            disclosure.observe(window == nil ? nil : request)
        }

        @objc private func toggle() {
            guard let request, let tree else { return }
            expand(!tree.outline.isExpanded(request.url.path))
        }

        func expand(_ expanded: Bool) {
            guard let request, let tree, !expanded || disclosure.canExpand else { return }
            tree.pendingReveal = nil
            tree.outline.setExpanded(request.url, expanded: expanded, showHidden: request.showHidden)
        }

        override func layout() {
            super.layout()
            let y = floor(bounds.midY - 8)
            arrow.frame = NSRect(x: indent, y: y, width: 16, height: 16)
            imageView?.frame = NSRect(x: indent + 18, y: y, width: 16, height: 16)
            badge?.frame = NSRect(x: indent + 26, y: isFlipped ? y + 8 : y - 1, width: 9, height: 9)
            textField?.frame = NSRect(x: indent + 39, y: floor(bounds.midY - 8.5), width: max(0, bounds.width - indent - 45), height: 17)
        }

        override func draw(_ dirtyRect: NSRect) {
            if let marker, current || hovered {
                let color = current ? highlight : NSColor.labelColor.withAlphaComponent(0.065)
                color.setFill()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 1), xRadius: 4, yRadius: 4).fill()
                if current {
                    marker.setFill()
                    NSBezierPath(roundedRect: NSRect(x: 3, y: bounds.midY - 7, width: 3, height: 14),
                                 xRadius: 1.5, yRadius: 1.5).fill()
                }
            }
            if focused {
                NSColor.keyboardFocusIndicatorColor.setStroke()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 4, yRadius: 4).stroke()
            }
            if current && marker == nil {
                highlight.setFill()
                NSBezierPath(roundedRect: NSRect(x: indent + 18, y: 2, width: max(0, bounds.width - indent - 24),
                                               height: bounds.height - 4), xRadius: 4, yRadius: 4).fill()
            }
            super.draw(dirtyRect)
        }
    }
}
