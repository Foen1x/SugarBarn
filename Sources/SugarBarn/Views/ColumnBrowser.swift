import FileCore
import SwiftUI

struct ColumnBrowser<CurrentColumn: View>: View {
    let browser: Browser
    let pane: Pane
    @ViewBuilder let currentColumn: () -> CurrentColumn

    var body: some View {
        let ancestors = pane.columnAncestors
        let currentPath = pane.directory?.path ?? pane.title
        GeometryReader { geometry in
            let width = geometry.size.width
            let ancestorWidth = width / CGFloat(max(5, ancestors.count + 1))
            let dividerWidth = min(1, ancestorWidth)
            HStack(spacing: 0) {
                ForEach(Array(ancestors.enumerated()), id: \.element.path) { index, folder in
                    let next = index + 1 < ancestors.count ? ancestors[index + 1] : pane.directory
                    AncestorColumn(browser: browser, pane: pane, directory: folder, next: next)
                        .frame(width: ancestorWidth - dividerWidth)
                    Divider().frame(width: dividerWidth)
                }
                VStack(spacing: 0) {
                    Text(pane.title).font(.caption.weight(.semibold)).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    Divider()
                    currentColumn()
                }
                .frame(width: width - CGFloat(ancestors.count) * ancestorWidth)
                .id(currentPath)
            }
            .frame(height: geometry.size.height)
        }
    }
}

extension Pane {
    var columnAncestors: [URL] {
        guard let url = directory else { return [] }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let volumeRoot = location?.volume?.root ?? URL(fileURLWithPath: "/", isDirectory: true)
        let root = url.pathComponents.starts(with: home.pathComponents)
            && home.pathComponents.starts(with: volumeRoot.pathComponents) ? home : volumeRoot
        var result: [URL] = []
        if url.pathComponents.starts(with: root.pathComponents) {
            var current = root
            for component in url.pathComponents.dropFirst(root.pathComponents.count) {
                result.append(current)
                current.appendPathComponent(component, isDirectory: true)
            }
        }
        return result
    }
}

private struct AncestorColumn: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let browser: Browser
    let pane: Pane
    let directory: URL
    let next: URL?
    @State private var rows: [FileEntry] = []
    @State private var unavailable = false
    @State private var watcher: DirectoryEvents?
    @State private var changes = 0
    @State private var subscription: DirectoryChanges.Subscription?
    @State private var lease: DirectoryChanges.Subscription?
    @State private var schedule: DirectoryRefreshSchedule?

    var body: some View {
        VStack(spacing: 0) {
            Button { navigate(directory) } label: {
                Text(directory.lastPathComponent.isEmpty ? "/" : directory.lastPathComponent)
                    .onDrag { NSItemProvider(object: directory as NSURL) }
            }
            .buttonStyle(AppButtonStyle.plain).font(.caption.weight(.semibold))
            .frame(maxWidth: .infinity, alignment: .leading).padding(8).help(directory.path)
            .focusable()
            .modifier(DirectoryNodeMenu(browser: browser, url: directory, pane: pane))
            Divider()
            if unavailable {
                Text("无法读取").font(.caption).foregroundStyle(.secondary).padding(8)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(rows) { file in
                            let selected = file.url.path == next?.path
                            let button = Button {
                                guard let current = try? FileEntry(URL(fileURLWithPath: file.url.path)),
                                      current.browsable == file.browsable else {
                                    showError("项目已变更", file.url.path)
                                    DirectoryListingStore.shared.invalidate(DirectoryChange(roots: [directory]))
                                    changes += 1
                                    return
                                }
                                if current.browsable { navigate(current.url) }
                                else { navigate(directory, selecting: [file.id]) }
                            } label: {
                                HStack {
                                    Image(nsImage: IconCache.icon(for: file, theme: browser.selectedFileIconTheme,
                                                                 light: colorScheme == .light))
                                        .resizable().frame(width: 17, height: 17)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(file.displayName(showExtensions: browser.settings.extensions)).lineLimit(1)
                                        ColumnCloudStatus(file: file)
                                    }
                                    Spacer(minLength: 0)
                                    if file.browsable { Image(systemName: "chevron.right").font(.caption2) }
                                }
                                .padding(.horizontal, 6).frame(height: 24)
                                .contentShape(Rectangle())
                                .background(selected ? theme.selectionColor() : .clear, in: RoundedRectangle(cornerRadius: 4))
                                .onDrag { NSItemProvider(object: file.url as NSURL) }
                            }
                            .buttonStyle(AppButtonStyle.plain).help(file.url.path)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            if file.browsable {
                                button.focusable()
                                    .modifier(DirectoryNodeMenu(browser: browser, url: file.url, pane: pane))
                            } else {
                                button
                            }
                        }
                    }.padding(4)
                }
            }
        }
        .background(ContextPaneActivation { browser.activate(pane) })
        .accessibilityLabel("分栏 · \(directory.lastPathComponent)")
        .onAppear { watchDirectory() }
        .onDisappear { watcher = nil; subscription = nil; lease = nil; schedule?.cancel(); schedule = nil }
        .onChange(of: browser.library.volumeRevision) { _, _ in
            DirectoryListingStore.shared.invalidate(DirectoryChange(roots: [directory]))
            watchDirectory()
        }
        .task(id: Refresh(hidden: browser.settings.hidden, changes: changes, volumes: browser.library.volumeRevision)) {
            let directory = directory
            let hidden = browser.settings.hidden
            do {
                let snapshot = try await DirectoryListingStore.shared.fetch(directory, hidden: hidden)
                let updated = await Task.detached(priority: .userInitiated) {
                    DirectorySort.name.order(snapshot.entries, ascending: true)
                }.value
                try Task.checkCancellation()
                if rows != updated { rows = updated }
                unavailable = false
            } catch {
                if !Task.isCancelled { unavailable = true }
            }
        }
    }

    private func watchDirectory() {
        watcher = nil
        lease = nil
        subscription = nil
        schedule?.cancel()
        guard let root = DirectoryEventRoot(directory) else { return }
        let scheduler = DirectoryRefreshSchedule { change in
            if !change.paths.isEmpty || !change.roots.isEmpty { changes += 1 }
        }
        schedule = scheduler
        watcher = DirectoryEvents(root: root) { [weak scheduler] events in
            let change = DirectoryChange(events: events, root: root).matching(root, recursive: false)
            Task { @MainActor in
                guard let scheduler, schedule === scheduler else { return }
                DirectoryListingStore.shared.invalidate(change)
                scheduler.submit(change)
            }
        }
        if watcher != nil { lease = DirectoryListingStore.shared.watching(root) }
        subscription = DirectoryChanges.shared.subscribe { [weak scheduler] change in
            guard let scheduler, schedule === scheduler else { return false }
            scheduler.submit(change.matching(root, recursive: false))
            return true
        }
    }

    private func navigate(_ url: URL, selecting: Set<String> = []) {
        browser.activate(pane)
        browser.navigate(LocationReference(url), in: pane, selecting: selecting)
    }

    private struct Refresh: Hashable {
        let hidden: Bool
        let changes: Int
        let volumes: Int
    }
}

private struct ColumnCloudStatus: View {
    let file: FileEntry
    @State private var status: CloudFileStatus?

    var body: some View {
        Group {
            if let status { Text(status.rawValue).font(.caption2).foregroundStyle(.secondary) }
        }
        .task(id: file) {
            status = nil
            while !Task.isCancelled {
                let queried = await CloudStatusCache.shared.status(for: file)
                guard !Task.isCancelled else { return }
                if status != queried { status = queried }
                guard let queried else { return }
                do { try await Task.sleep(for: queried == .downloading ? .seconds(2) : .seconds(10)) }
                catch { return }
            }
        }
    }
}
