import AppKit
import FileCore
import SwiftUI

struct DualBrowseView<Details: View>: View {
    static var minimumWidth: CGFloat { 276 }

    let browser: Browser
    let pane: Pane
    let root: URL
    @ViewBuilder let details: () -> Details

    var body: some View {
        let symbol = browser.library.standardDirectories.first { $0.1.path == root.path }?.2
        HSplitView {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        DirectoryTreeBranch(url: root, rootSymbol: symbol, browser: browser, pane: pane,
                                            currentDirectory: pane.directory?.resolvingSymlinksInPath(), expandsInitially: true) { path in
                            proxy.scrollTo(path)
                        }
                        .id(root.path)
                    }
                    .padding(6)
                }
            }
            .id(pane.id)
            .frame(minWidth: 125, idealWidth: 200, maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("文件夹树")
            .background(InitialDualBrowseDivider().accessibilityHidden(true))

            details()
                .frame(minWidth: 150, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
        }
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
        ForEach(roots) { root in
            DirectoryTreeBranch(url: root.url, title: root.title, rootSymbol: root.symbol, browser: browser)
        }
    }

    private var roots: [Root] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var roots = [Root(url: home, title: "个人目录", symbol: "house")]
        var seen = Set([home.path])
        for volume in browser.library.knownVolumes {
            if let url = volume.availableURL, seen.insert(url.path).inserted {
                roots.append(Root(url: url, title: volume.volume?.name ?? volume.name,
                                  symbol: url.path == "/" ? "internaldrive" : "externaldrive"))
            }
        }
        return roots
    }

    private struct Root: Identifiable {
        let url: URL
        let title: String
        let symbol: String
        var id: String { url.path }
    }
}

private struct DirectoryTreeBranch: View {
    let url: URL
    var title: String? = nil
    var rootSymbol: String? = nil
    var isRoot = true
    let browser: Browser
    var pane: Pane? = nil
    var currentDirectory: URL? = nil
    var expandsInitially = false
    var reveal: ((String) -> Void)? = nil
    @Environment(\.appTheme) private var theme
    @State private var expanded = false
    @State private var children: [FileEntry] = []
    @State private var error: String?
    @State private var loading = false
    @State private var revision = 0
    @State private var watcher: DirectoryEvents?

    private var selected: Bool {
        guard let currentDirectory else { return false }
        return currentDirectory.path == url.resolvingSymlinksInPath().path
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if loading { ProgressView().controlSize(.small).padding(4) }
            if let error {
                Button("选择位置授权…") {
                    if let pane { browser.activate(pane) }
                    browser.grantLocation()
                }
                .font(.caption).help(error)
            }
            ForEach(children) { item in
                DirectoryTreeBranch(url: item.url, isRoot: false, browser: browser, pane: pane,
                                    currentDirectory: currentDirectory, reveal: reveal)
            }
        } label: {
            Button(action: navigate) {
                Label {
                    Text(title ?? (url.path == "/" ? "/" : url.lastPathComponent))
                } icon: {
                    NavigationFolderIcon(url: url, fileTheme: browser.selectedFileIconTheme,
                                         personalized: isRoot, symbol: rootSymbol)
                }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .background(selected ? theme.selectionColor() : Color.clear, in: RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(AppButtonStyle.plain)
            .focusable()
            .help(url.path)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .onKeyPress(.rightArrow) { expanded = true; return .handled }
            .onKeyPress(.leftArrow) { expanded = false; return .handled }
            .modifier(DirectoryNodeMenu(browser: browser, url: url, pane: pane))
        }
        .id(url.path)
        .padding(.vertical, 3).padding(.leading, 4)
        .onAppear {
            if expandsInitially { expanded = true }
            watchDirectory()
        }
        .onChange(of: currentDirectory, initial: true) { _, directory in
            if let directory, !selected,
               directory.pathComponents.starts(with: url.resolvingSymlinksInPath().pathComponents) { expanded = true }
        }
        .task(id: selected) {
            guard selected else { return }
            await Task.yield()
            if !Task.isCancelled { reveal?(url.path) }
        }
        .onDisappear { watcher = nil }
        .onChange(of: expanded) { _, _ in watchDirectory() }
        .task(id: Query(expanded: expanded, hidden: browser.settings.hidden, revision: revision,
                        volumes: browser.library.volumeRevision, operations: browser.operations.revision)) {
            guard expanded else { loading = false; return }
            loading = children.isEmpty
            let url = url
            let hidden = browser.settings.hidden
            let cancel = CancellationFlag()
            let result = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) {
                    Result {
                        let entries = try DirectoryReader.entries(in: url, showHidden: hidden, cancel: cancel,
                                                                  includeDetailMetadata: false)
                        return DirectorySort.name.order(entries.filter(\.browsable), ascending: true)
                    }
                }.value
            } onCancel: {
                cancel.cancel()
            }
            guard !Task.isCancelled else { return }
            loading = false
            switch result {
            case .success(let entries):
                children = entries
                error = nil
            case .failure(let problem):
                children = []
                error = problem.localizedDescription
            }
        }
    }

    private func navigate() {
        guard let pane else { browser.go(url, startsBrowseRoot: true); return }
        browser.activate(pane)
        if !selected || pane.hasSearch {
            browser.navigate(LocationReference(url), in: pane, focusFiles: false)
        }
    }

    private func watchDirectory() {
        watcher = expanded ? DirectoryEvents(path: url.path) { revision += 1 } : nil
    }

    private struct Query: Equatable {
        let expanded: Bool
        let hidden: Bool
        let revision: Int
        let volumes: Int
        let operations: Int
    }
}
