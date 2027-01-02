import AppKit
import FileCore
import SwiftUI

struct DirectoryTreeOrder: Codable, Equatable, Sendable {
    enum Criterion: String, Codable, CaseIterable, Sendable {
        case name, created, modified, accessed

        var title: String {
            switch self {
            case .name: "名称"
            case .created: "创建日期"
            case .modified: "修改日期"
            case .accessed: "最后访问日期"
            }
        }
    }

    var criterion = Criterion.name
    var ascending = true

    private var dateKey: URLResourceKey? {
        switch criterion {
        case .name: nil
        case .created: .creationDateKey
        case .modified: .contentModificationDateKey
        case .accessed: .contentAccessDateKey
        }
    }

    var reader: DirectoryOutline.Reader {
        { url, hidden, cancel in
            let folders = try DirectoryReader.folders(in: url, showHidden: hidden, dateKey: dateKey, cancel: cancel)
            let dates = Dictionary(uniqueKeysWithValues: folders.compactMap { folder in
                let date: Date?
                switch criterion {
                case .name: date = nil
                case .created: date = folder.created
                case .modified: date = folder.modified
                case .accessed: date = folder.accessed
                }
                return date.map { (folder.id, $0) }
            })
            return sorted(folders, dates: dates)
        }
    }

    func dates(for folders: [FileEntry]) -> [String: Date] {
        guard let key = dateKey else { return [:] }
        return Dictionary(uniqueKeysWithValues: folders.compactMap { folder in
            if criterion == .modified, let modified = folder.modified { return (folder.id, modified) }
            guard let values = try? folder.url.resourceValues(forKeys: [key]),
                  let value = values.allValues[key] as? Date else { return nil }
            return (folder.id, value)
        })
    }

    func sorted(_ folders: [FileEntry], dates: [String: Date]) -> [FileEntry] {
        if criterion == .name { return DirectorySort.name.order(folders, ascending: ascending) }
        return folders.sorted { lhs, rhs in
            let left = dates[lhs.id] ?? .distantPast
            let right = dates[rhs.id] ?? .distantPast
            if left != right { return ascending ? left < right : left > right }
            let comparison = lhs.name.localizedStandardCompare(rhs.name)
            if comparison == .orderedSame { return lhs.id < rhs.id }
            return ascending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
    }

}

struct DualBrowseView<Details: View>: View {
    @Environment(\.workspaceStyle) private var workspaceStyle
    @Environment(\.appTheme) private var theme
    let browser: Browser
    let pane: Pane
    let root: URL
    @ViewBuilder let details: () -> Details

    var body: some View {
        let showsRoot = browser.settings.showsDualBrowseRoot ?? false
        let symbol = showsRoot ? browser.library.standardDirectories.first { $0.1.path == root.path }?.2 : nil
        HSplitView {
            VStack(spacing: 0) {
                sortMenu
                Divider().opacity(workspaceStyle == .fluent ? 0.4 : 1)
                FolderTree(root: FolderTreeRoot(url: root, symbol: symbol), browser: browser, pane: pane,
                           order: pane.directoryTreeOrder, showsRoot: showsRoot)
                    .id(root.path)
            }
            .frame(minWidth: 125, idealWidth: 200, maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("文件夹树")
            .background(InitialDualBrowseDivider().accessibilityHidden(true))

            details()
                .frame(minWidth: pane.minimumListWidth, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
        }
    }

    private var sortMenu: some View {
        Menu {
            Picker("排序方式", selection: Binding(
                get: { pane.directoryTreeOrder.criterion },
                set: {
                    pane.directoryTreeOrder.criterion = $0
                    browser.saveWorkspace()
                }
            )) {
                ForEach(DirectoryTreeOrder.Criterion.allCases, id: \.self) { criterion in
                    Text(criterion.title).tag(criterion)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Picker("排序方向", selection: Binding(
                get: { pane.directoryTreeOrder.ascending },
                set: {
                    pane.directoryTreeOrder.ascending = $0
                    browser.saveWorkspace()
                }
            )) {
                Text("升序").tag(true)
                Text("降序").tag(false)
            }
            .pickerStyle(.inline)
        } label: {
            Label {
                Text(pane.directoryTreeOrder.criterion.title)
                    .foregroundColor(theme.palette.map { Color(nsColor: $0.text) })
            } icon: {
                Image(systemName: "arrow.up.arrow.down")
            }
            .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .font(.caption)
        .padding(.horizontal, 8)
        .frame(height: 27)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("文件夹树排序")
        .help("文件夹树排序")
    }
}

private struct InitialDualBrowseDivider: NSViewRepresentable {
    func makeNSView(context: Context) -> DividerPositioner { DividerPositioner() }
    func updateNSView(_ nsView: DividerPositioner, context: Context) {}

    final class DividerPositioner: NSView {
        private var positioned = false
        private var pending = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            schedulePosition()
        }

        override func layout() {
            super.layout()
            schedulePosition()
        }

        private func schedulePosition() {
            guard window != nil, !positioned, !pending else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pending = false
                self.positionDivider()
            }
        }

        private func positionDivider() {
            var ancestor = superview
            while let view = ancestor {
                if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count == 2 {
                    let width = split.bounds.width - split.dividerThickness
                    guard width >= 275 else { return }
                    positioned = true
                    split.setPosition(max(125, min(width * 0.30, width - 150)), ofDividerAt: 0)
                    return
                }
                ancestor = view.superview
            }
        }
    }
}

struct DirectoryTree: View {
    let browser: Browser

    var body: some View {
        ForEach(roots, id: \.url) { root in
            FolderTree(root: root, browser: browser)
        }
    }

    private var roots: [FolderTreeRoot] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var roots = [FolderTreeRoot(url: home, title: "个人目录", symbol: "house")]
        var seen = Set([home.path])
        for volume in browser.library.knownVolumes {
            if let url = volume.availableURL, seen.insert(url.path).inserted {
                roots.append(FolderTreeRoot(url: url, title: volume.volume?.name ?? volume.name,
                                            symbol: url.path == "/" ? "internaldrive" : "externaldrive"))
            }
        }
        return roots
    }
}

struct FolderTreeRoot: Equatable {
    let url: URL
    var title: String?
    var symbol: String?
}

// Keep expansion and reveal state independent of the lifetime of a reusable cell.
@MainActor
final class FolderTreeState {
    let outline = DirectoryOutline(foldersOnly: true)
    var pendingReveal: String?
    private weak var owner: Pane?

    func saveExpansion(root: URL) {
        owner?.browseTreeExpansion = (root.path, outline.expanded)
    }

    // The view is keyed by root. Keep just the expansion paths on inactive
    // panes, and keep the common branches and their watchers alive in the view.
    func bind(_ pane: Pane, root: URL, hidden: Bool, showsRoot: Bool = true) {
        guard owner !== pane else { return }
        saveExpansion(root: root)
        owner = pane
        pendingReveal = nil
        var target: Set<String> = [root.path]
        if let saved = pane.browseTreeExpansion, saved.root == root.path { target = saved.paths }
        if !showsRoot { target.insert(root.path) }
        let current = outline.expanded
        for path in current.subtracting(target) {
            outline.setExpanded(URL(fileURLWithPath: path, isDirectory: true), expanded: false, showHidden: hidden)
        }
        for path in target.subtracting(current).sorted() {
            outline.setExpanded(URL(fileURLWithPath: path, isDirectory: true), expanded: true, showHidden: hidden)
        }
    }
}

struct FolderTree: View {
    let root: FolderTreeRoot
    let browser: Browser
    var pane: Pane?
    var order = DirectoryTreeOrder()
    var showsRoot = true
    @State private var tree = FolderTreeState()
    private var outline: DirectoryOutline { tree.outline }
    @State private var selectedPath: String?
    @State private var revealRequest: String?
    @State private var visibleRows: [Row] = []
    @State private var renderedRevision: Int?

    private struct Location: Equatable {
        var paneID: UUID?
        var directory: URL?
    }

    enum RowKind: Hashable {
        case folder
        case hiddenRoot
        case loading
        case error(String)
    }

    struct Row: Identifiable, Equatable {
        struct ID: Hashable { let path: String; let kind: RowKind }
        let folder: FolderTreeRoot
        let depth: Int
        let kind: RowKind
        var id: ID { ID(path: folder.url.path, kind: kind) }
    }

    var body: some View {
        let revision = outline.revision
        let displayed = renderedRevision == nil && (showsRoot || root.url.path != "/")
            ? [Row(folder: root, depth: 0, kind: showsRoot ? .folder : .hiddenRoot)] : visibleRows
        FolderTreeTable(browser: browser, pane: pane, tree: tree, rows: displayed,
                        revision: renderedRevision, selectedPath: selectedPath, revealPath: revealRequest,
                        showsRoot: showsRoot, hidden: browser.settings.hidden,
                        icons: browser.selectedFileIconTheme, iconRevision: FileIconThemeStore.shared.revision)
            .frame(height: pane == nil ? CGFloat(displayed.count) * FolderTreeTable.rowHeight : nil)
            .onChange(of: order, initial: true) { _, order in
                outline.setOrder(order)
            }
            .onChange(of: browser.settings.hidden) { _, hidden in outline.refresh(showHidden: hidden) }
            .onChange(of: browser.library.volumeRevision) { _, _ in outline.refresh(showHidden: browser.settings.hidden) }
            .onChange(of: showsRoot, initial: true) { _, showsRoot in
                if !showsRoot { outline.setExpanded(root.url, expanded: true, showHidden: browser.settings.hidden) }
                updateVisibleRows(force: true)
            }
            .onChange(of: Location(paneID: pane?.id, directory: pane?.directory), initial: true) { _, location in
                if let pane { tree.bind(pane, root: root.url, hidden: browser.settings.hidden, showsRoot: showsRoot) }
                let path = location.directory.flatMap(pathInTree)
                selectedPath = path
                tree.pendingReveal = path
                if path == nil { revealRequest = nil }
                advanceReveal()
            }
            .onChange(of: revision) { _, _ in
                updateVisibleRows()
                advanceReveal()
            }
            .onDisappear { tree.saveExpansion(root: root.url) }
    }

    private func pathInTree(_ directory: URL) -> String? {
        let rootParts = root.url.resolvingSymlinksInPath().pathComponents
        let directoryParts = directory.resolvingSymlinksInPath().pathComponents
        guard directoryParts.starts(with: rootParts) else { return nil }
        return directoryParts.dropFirst(rootParts.count).reduce(root.url) { $0.appendingPathComponent($1) }.path
    }

    private func updateVisibleRows(force: Bool = false) {
        let revision = outline.revision
        if !force, renderedRevision == revision { return }
        defer { renderedRevision = revision }
        if !force, renderedRevision == revision - 1, let path = outline.changedPath,
           let start = visibleRows.firstIndex(where: { row in
               guard row.folder.url.path == path else { return false }
               return row.kind == .folder || row.kind == .hiddenRoot
           }) {
            let row = visibleRows[start]
            var end = start + 1
            while end < visibleRows.count {
                let next = visibleRows[end]
                if row.kind == .hiddenRoot && path == root.url.path { end = visibleRows.count; break }
                if next.depth <= row.depth { break }
                end += 1
            }
            visibleRows.replaceSubrange(start..<end, with: rows(from: row.folder, depth: row.depth, showsFolder: row.kind == .folder))
        } else {
            visibleRows = rows(from: root, depth: 0, showsFolder: showsRoot)
        }
    }

    private func rows(from root: FolderTreeRoot, depth: Int, showsFolder: Bool) -> [Row] {
        var rows: [Row] = []
        func append(_ folder: FolderTreeRoot, depth: Int, showFolder: Bool = true) {
            let path = folder.url.path
            if showFolder || path != "/" {
                rows.append(Row(folder: folder, depth: depth, kind: showFolder ? .folder : .hiddenRoot))
            }
            guard outline.isExpanded(path) else { return }
            let childDepth = showFolder ? depth + 1 : depth
            if outline.isLoading(path) { rows.append(Row(folder: folder, depth: childDepth, kind: .loading)) }
            if let error = outline.error(for: path) { rows.append(Row(folder: folder, depth: childDepth, kind: .error(error))) }
            for child in outline.children(of: path) {
                append(FolderTreeRoot(url: child.url), depth: childDepth)
            }
        }
        append(root, depth: depth, showFolder: showsFolder)
        return rows
    }

    private func advanceReveal() {
        guard let target = tree.pendingReveal else { return }
        let targetParts = (target as NSString).pathComponents
        var node = root.url
        for component in targetParts.dropFirst(node.pathComponents.count) {
            let path = node.path
            outline.setExpanded(node, expanded: true, showHidden: browser.settings.hidden)
            guard let next = outline.children(of: path).first(where: { $0.name == component }) else { return }
            node = next.url
        }
        tree.pendingReveal = nil
        revealRequest = target
    }
}
