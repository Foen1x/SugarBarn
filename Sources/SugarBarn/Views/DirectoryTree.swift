import AppKit
import FileCore
import SwiftUI
import UniformTypeIdentifiers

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
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if !showsRoot, root.path != "/" {
                                parentRow(root.deletingLastPathComponent())
                            }
                            FolderTree(root: FolderTreeRoot(url: root, symbol: symbol), browser: browser, pane: pane,
                                       order: pane.directoryTreeOrder, showsRoot: showsRoot, reveal: { proxy.scrollTo($0) })
                        }
                        .id(root.path)
                        .padding(6)
                    }
                }
            }
            .id(pane.id)
            .frame(minWidth: 125, idealWidth: 200, maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("文件夹树")
            .background(InitialDualBrowseDivider().accessibilityHidden(true))

            details()
                .frame(minWidth: pane.minimumListWidth, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
        }
    }

    private func parentRow(_ parent: URL) -> some View {
        let navigate = {
            browser.activate(pane)
            browser.navigate(LocationReference(parent), in: pane, focusFiles: false, startsBrowseRoot: true)
        }
        return Label {
            Text("..")
        } icon: {
            Image(systemName: "arrow.up")
                .font(.system(size: 11, weight: .medium))
                .frame(width: NavigationFolderIcon.side, height: NavigationFolderIcon.side)
        }
        .padding(.leading, NavigationFolderIcon.side + 2)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: navigate)
        .focusable()
        .onKeyPress(.return) { navigate(); return .handled }
        .help("上级目录 · \(parent.path)")
        .accessibilityLabel("上级目录")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { navigate() }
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
            Label(pane.directoryTreeOrder.criterion.title, systemImage: "arrow.up.arrow.down")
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

private struct FolderTreeRoot: Equatable {
    let url: URL
    var title: String?
    var symbol: String?
}

private struct FolderTree: View {
    let root: FolderTreeRoot
    let browser: Browser
    var pane: Pane?
    var order = DirectoryTreeOrder()
    var showsRoot = true
    var reveal: ((String) -> Void)?
    @State private var outline = DirectoryOutline(foldersOnly: true)
    @State private var selectedPath: String?
    @State private var pendingReveal: String?
    @State private var revealRequest: String?
    @State private var visibleRows: [Row] = []
    @State private var renderedRevision: Int?

    private enum RowKind: Hashable {
        case folder
        case hiddenRoot
        case loading
        case error(String)
    }

    private struct Row: Identifiable {
        struct ID: Hashable { let path: String; let kind: RowKind }
        let folder: FolderTreeRoot
        let depth: Int
        let kind: RowKind
        var id: ID { ID(path: folder.url.path, kind: kind) }
    }

    var body: some View {
        let revision = outline.revision
        let displayed = visibleRows.isEmpty ? [Row(folder: root, depth: 0, kind: showsRoot ? .folder : .hiddenRoot)] : visibleRows
        ForEach(displayed) { row in
            switch row.kind {
            case .folder:
                FolderTreeRow(folder: row.folder, isRoot: row.folder.url == root.url, browser: browser, pane: pane,
                              selected: row.folder.url.path == selectedPath,
                              expanded: outline.isExpanded(row.folder.url.path)) { expanded in
                    pendingReveal = nil
                    outline.setExpanded(row.folder.url, expanded: expanded, showHidden: browser.settings.hidden)
                }
                .id(row.folder.url.path)
                .padding(.leading, indentation(row.depth))
            case .hiddenRoot:
                Color.clear.frame(height: 1).accessibilityHidden(true)
            case .loading:
                ProgressView().controlSize(.small)
                    .padding(4)
                    .padding(.leading, indentation(row.depth))
            case .error(let message):
                Button("选择位置授权…") {
                    if let pane { browser.activate(pane) }
                    browser.grantLocation()
                }
                .font(.caption)
                .help(message)
                .padding(.leading, indentation(row.depth))
            }
        }
        .onChange(of: order, initial: true) { _, order in
            outline.setOrder(order)
        }
        .onChange(of: browser.settings.hidden) { _, hidden in outline.refresh(showHidden: hidden) }
        .onChange(of: browser.library.volumeRevision) { _, _ in outline.refresh(showHidden: browser.settings.hidden) }
        .onChange(of: showsRoot, initial: true) { _, showsRoot in
            if !showsRoot { outline.setExpanded(root.url, expanded: true, showHidden: browser.settings.hidden) }
            updateVisibleRows(force: true)
        }
        .onChange(of: pane?.directory, initial: true) { _, directory in
            guard let directory else {
                selectedPath = nil
                pendingReveal = nil
                revealRequest = nil
                return
            }
            outline.setExpanded(root.url, expanded: true, showHidden: browser.settings.hidden)
            let rootParts = root.url.resolvingSymlinksInPath().pathComponents
            let directoryParts = directory.resolvingSymlinksInPath().pathComponents
            guard directoryParts.starts(with: rootParts) else { return }
            let path = directoryParts.dropFirst(rootParts.count).reduce(root.url) { $0.appendingPathComponent($1) }.path
            selectedPath = path
            pendingReveal = path
            advanceReveal()
        }
        .onChange(of: revision) { _, _ in
            updateVisibleRows()
            advanceReveal()
        }
        .task(id: revealRequest) {
            guard let path = revealRequest, showsRoot || path != root.url.path else { return }
            await Task.yield()
            if !Task.isCancelled { reveal?(path) }
        }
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
            rows.append(Row(folder: folder, depth: depth, kind: showFolder ? .folder : .hiddenRoot))
            let path = folder.url.path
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

    private func indentation(_ depth: Int) -> CGFloat {
        NavigationFolderIcon.side * CGFloat(depth)
    }

    private func advanceReveal() {
        guard let target = pendingReveal else { return }
        let targetParts = (target as NSString).pathComponents
        var node = root.url
        for component in targetParts.dropFirst(node.pathComponents.count) {
            let path = node.path
            outline.setExpanded(node, expanded: true, showHidden: browser.settings.hidden)
            guard let next = outline.children(of: path).first(where: { $0.name == component }) else { return }
            node = next.url
        }
        pendingReveal = nil
        revealRequest = target
    }
}

private struct FolderTreeRow: View {
    let folder: FolderTreeRoot
    let isRoot: Bool
    let browser: Browser
    let pane: Pane?
    let selected: Bool
    let expanded: Bool
    let setExpanded: (Bool) -> Void
    @Environment(\.appTheme) private var theme
    @State private var disclosure = DirectoryDisclosure()

    var body: some View {
        let url = folder.url
        let name = folder.title ?? (url.path == "/" ? "/" : url.lastPathComponent)
        let request = DirectoryDisclosure.Request(url: url, showHidden: browser.settings.hidden, foldersOnly: true,
                                                  watchRoot: isRoot)
        HStack(spacing: 2) {
            if disclosure.canExpand {
                TreeDisclosureButton(name: name, expanded: expanded) { setExpanded(!expanded) }
            } else {
                Color.clear.frame(width: NavigationFolderIcon.side, height: NavigationFolderIcon.side)
                    .accessibilityHidden(true)
            }
            Button {
                if let pane {
                    browser.activate(pane)
                    let event = NSApp.currentEvent
                    let doubleClicked = event?.type == .leftMouseUp && event?.clickCount == 2
                    if doubleClicked || !selected || pane.hasSearch {
                        browser.navigate(LocationReference(url), in: pane, focusFiles: false, startsBrowseRoot: doubleClicked)
                    }
                } else {
                    browser.go(url, startsBrowseRoot: true)
                }
            } label: {
                Label {
                    Text(name)
                } icon: {
                    NavigationFolderIcon(url: url, fileTheme: browser.selectedFileIconTheme,
                                         personalized: isRoot, symbol: folder.symbol)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .background(selected ? theme.selectionColor() : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                .onDrag { NSItemProvider(object: url as NSURL) }
                .onDrop(of: [UTType.fileURL], delegate: FolderTreeDrop(browser: browser, target: url))
            }
            .buttonStyle(AppButtonStyle.plain)
            .focusable()
            .help(url.path)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .onKeyPress(.rightArrow) { if disclosure.canExpand { setExpanded(true) }; return .handled }
            .onKeyPress(.leftArrow) { setExpanded(false); return .handled }
            .modifier(DirectoryNodeMenu(browser: browser, url: url, pane: pane))
        }
        .padding(.vertical, 3)
        .onAppear { disclosure.observe(request) }
        .onChange(of: request) { _, request in disclosure.observe(request) }
        .onDisappear { disclosure.observe(nil) }
    }
}

private struct FolderTreeDrop: DropDelegate {
    let browser: Browser
    let target: URL

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard info.hasItemsConforming(to: [UTType.fileURL]), browser.canWrite(target) else {
            return DropProposal(operation: .forbidden)
        }
        return DropProposal(operation: NSEvent.modifierFlags.contains(.option) ? .copy : .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        let providers = info.itemProviders(for: [UTType.fileURL])
        guard !providers.isEmpty, browser.canWrite(target) else { return false }
        let copies = NSEvent.modifierFlags.contains(.option)
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                if let url = await fileURL(from: provider), url.isFileURL { urls.append(url) }
            }
            guard !urls.isEmpty,
                  urls.allSatisfy({ (try? FileOperations.destinationAllowed(source: $0, directory: target)) != nil }) else { return }
            let kind = copies ? .copy : FileOperations.defaultKind(sources: urls, target: target)
            browser.transfer(urls, to: target, kind: kind)
        }
        return true
    }

    private func fileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}

private struct TreeDisclosureButton: View {
    let name: String
    let expanded: Bool
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .animation(.easeOut(duration: 0.12), value: expanded)
                .frame(width: NavigationFolderIcon.side, height: NavigationFolderIcon.side)
                .background {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(hovering ? Color.primary.opacity(0.12) : .clear)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("\(expanded ? "折叠" : "展开") \(name)")
    }
}
