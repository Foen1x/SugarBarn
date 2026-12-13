import AppKit
import FileCore
import SwiftUI
import UniformTypeIdentifiers

private enum QuickAccessDrag {
    static let type = UTType.utf8PlainText
    static let prefix = "Macosplorer/QuickAccess/"

    static func provider(for id: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { complete in
            complete(Data((prefix + id).utf8), nil)
            return nil
        }
        return provider
    }
}

struct Sidebar: View {
    let browser: Browser
    @FocusState private var navigationFocused: Bool
    @Environment(\.openSettings) private var openSettings
    @Environment(\.appTheme) private var theme

    var body: some View {
        let _ = browser.library.volumeRevision
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(browser.settings.orderedSidebarSections.filter(browser.settings.showsSidebar), id: \.self) { section in
                    panel(section)
                }
            }
            .padding(10)
        }
        .focusable().focused($navigationFocused)
        .focusSection()
        .background(theme.sidebarBackground)
        .accessibilityLabel("文件导航")
        .onChange(of: browser.sidebarFocus) { _, _ in navigationFocused = true }
    }

    @ViewBuilder
    private func panel(_ section: SidebarSection) -> some View {
        switch section {
        case .quickAccess: quickAccess
        case .smartFolders: if !browser.library.smartFolders.isEmpty { smartFolders }
        case .libraries: resourceLibraries
        case .remote: remoteLocations
        case .directoryTree: directoryTree
        case .locations: locations
        case .network: networkVolumes
        case .cloud: cloudLocations
        case .home: EmptyView()
        }
    }

    private var quickAccess: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                section(SidebarSection.quickAccess.title)
                Spacer()
                Button("增加到快速访问", systemImage: "plus", action: chooseQuickAccessFolder)
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("增加到快速访问…")
                    .padding(.top, 9)
            }
            .contentShape(Rectangle())
            .contextMenu { ConfiguredMenuActions(browser: browser, object: .location, defaults: browser.quickAccessControls) }
            .modifier(KeyboardContextMenu { browser.configuredMenu(.location, defaults: browser.quickAccessControls) })
            .onDrop(of: [QuickAccessDrag.type, .fileURL], isTargeted: nil) { providers in
                dropQuickAccess(providers, beside: nil, after: true)
            }
            ForEach(browser.library.visibleQuickAccessItems) { item in
                quickAccessRow(item)
            }
        }
    }

    private func quickAccessRow(_ item: QuickAccessItem) -> some View {
        quickAccessLabel(item)
        .padding(.trailing, 23)
        .overlay(alignment: .trailing) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
                .opacity(0.55)
                .frame(width: 23, height: 25)
                .contentShape(Rectangle())
                .help("拖动排序")
                .accessibilityLabel("拖动排序 \(item.name)")
                .onDrag { QuickAccessDrag.provider(for: item.id) }
        }
        .onDrop(of: [QuickAccessDrag.type, .fileURL], isTargeted: nil) { providers, point in
            dropQuickAccess(providers, beside: item.id, after: point.y >= 13)
        }
        .contextMenu {
            ConfiguredMenuActions(browser: browser, object: .location, defaults: browser.quickAccessMenu(item))
        }
        .modifier(KeyboardContextMenu { browser.configuredMenu(.location, defaults: browser.quickAccessMenu(item)) })
    }

    @ViewBuilder private func quickAccessLabel(_ item: QuickAccessItem) -> some View {
        switch item.destination {
        case .recentFiles:
            row(item.name, icon: item.icon, selected: browser.pane.isRecentFiles) {
                browser.showRecentFiles()
            }.help("从 Spotlight 读取最近使用的文件")
        case .pin(let pin):
            locationRow(pin, icon: item.icon)
        case .standardDirectory(let url):
            row(item.name, icon: item.icon, selected: browser.pane.directory?.path == url.path) {
                browser.go(url)
            }
            .help(url.path)
        }
    }

    private func chooseQuickAccessFolder() {
        browser.library.chooseQuickAccessFolder(startingAt: browser.pane.directory)
    }

    private func dropQuickAccess(_ providers: [NSItemProvider], beside target: String?, after: Bool) -> Bool {
        let library = browser.library
        let folders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        if folders.isEmpty {
            guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(QuickAccessDrag.type.identifier) }) else {
                return false
            }
            provider.loadDataRepresentation(forTypeIdentifier: QuickAccessDrag.type.identifier) { data, _ in
                guard let data, let payload = String(data: data, encoding: .utf8),
                      payload.hasPrefix(QuickAccessDrag.prefix) else { return }
                let id = String(payload.dropFirst(QuickAccessDrag.prefix.count))
                Task { @MainActor in library.moveQuickAccess(id, beside: target, after: after) }
            }
            return true
        }
        let loads = DispatchGroup()
        var dropped: [Int: URL] = [:]
        for (index, provider) in folders.enumerated() {
            loads.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                Task { @MainActor in
                    dropped[index] = url
                    loads.leave()
                }
            }
        }
        loads.notify(queue: .main) {
            let urls = folders.indices.compactMap { dropped[$0] }
            for url in after && target != nil ? Array(urls.reversed()) : urls {
                library.addQuickAccessFolder(url, beside: target, after: after)
            }
        }
        return true
    }

    @ViewBuilder
    private var smartFolders: some View {
        section(SidebarSection.smartFolders.title)
        ForEach(browser.library.smartFolders) { folder in
            row(folder.name, icon: "folder.badge.gearshape", selected: browser.pane.smartFolderID == folder.id,
                detail: folder.root.availableURL == nil ? "离线 · \(folder.root.name)" : nil) {
                browser.openSmartFolder(folder)
            }
            .help(folder.root.url.path)
            .contextMenu {
                Button("编辑搜索条件…") { browser.editAdvancedSearch(folder) }
                Button("移除智能文件夹") { browser.library.smartFolders.removeAll { $0.id == folder.id } }
            }
        }
    }

    @ViewBuilder
    private var directoryTree: some View {
        section(SidebarSection.directoryTree.title)
        TreeBranch(url: FileManager.default.homeDirectoryForCurrentUser, treeRoot: true, browser: browser)
        ForEach(browser.library.knownVolumes) { volume in
            if let root = volume.availableURL {
                TreeBranch(url: root, title: volume.volume?.name ?? volume.name, browser: browser)
            }
        }
    }

    @ViewBuilder
    private var locations: some View {
        section(SidebarSection.locations.title)
        ForEach(browser.library.knownVolumes) { volume in
            locationRow(volume, title: volume.volume?.name ?? volume.name, icon: "externaldrive")
                .contextMenu { ConfiguredMenuActions(browser: browser, object: .location, defaults: browser.volumeMenu(volume)) }
                .modifier(KeyboardContextMenu { browser.configuredMenu(.location, defaults: browser.volumeMenu(volume)) })
        }
    }

    @ViewBuilder
    private var remoteLocations: some View {
        HStack {
            section(SidebarSection.remote.title)
            Spacer()
            Button("远程连接设置", systemImage: "plus") { editRemote(nil) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).padding(.top, 9)
        }
        ForEach(browser.library.remoteMappings) { mapping in
            let state = RemoteSessions.shared.status[mapping.id] ?? .idle
            let mounts = RemoteMounts.shared
            let mountStatus = mounts.status[mapping.id] == nil ? nil : mounts.displayStatus(for: mapping).label
            let connection = mounts.releasing.contains(mapping.id) ? "正在断开或推出" : mapping.enabled ? state.label : "已停用"
            let detail = [connection, mapping.readOnly ? "只读" : nil, mountStatus].compactMap { $0 }.joined(separator: " · ")
            row(mapping.name, icon: "network", selected: browser.pane.remoteLocation?.mappingID == mapping.id, detail: detail) {
                browser.openRemoteMapping(mapping)
            }
            .help(mapping.remoteRoot.absolute)
            .contextMenu { ConfiguredMenuActions(browser: browser, object: .location, defaults: remoteMenu(mapping, state: state)) }
            .modifier(KeyboardContextMenu { browser.configuredMenu(.location, defaults: remoteMenu(mapping, state: state)) })
        }
    }

    private func remoteMenu(_ mapping: RemoteMapping, state: RemoteSessions.Status) -> MenuParts {
        var access = MenuParts(primary: [
            FileCommand(title: state.online ? "断开连接" : "连接", icon: "network", key: state.online ? "disconnect" : "connect",
                        reason: mapping.enabled ? nil : "映射已停用") {
                if state.online { browser.requestRemoteDisconnect(mapping) }
                else { RemoteSessions.shared.prepare(mapping, reason: .explicit); browser.openRemoteMapping(mapping) }
            },
            FileCommand(title: "在新标签打开", icon: "plus.square", key: "newTab") { browser.openRemoteMapping(mapping, inNewTab: true) },
            FileCommand(title: "编辑映射…", icon: "pencil", key: "editMapping") { editRemote(mapping.id) },
            FileCommand(title: mapping.enabled ? "停用映射" : "启用映射", icon: "power", key: "disableMapping") {
                let change = {
                    if let index = browser.library.remoteMappings.firstIndex(of: mapping) {
                        browser.library.remoteMappings[index].enabled = !mapping.enabled
                    }
                }
                if mapping.enabled { RemoteMounts.shared.release(mapping, then: change) } else { change() }
            }
        ])
        if browser.library.sshConnections.first(where: { $0.id == mapping.connectionID })?.permitsLegacySCP == true {
            access.more.append(FileCommand(title: "旧 SCP 传输已知路径…", icon: "arrow.left.arrow.right", key: "legacySCP") {
                browser.legacySCPRequest = mapping
            })
        }
        if mapping.mount != nil {
            let mounts = RemoteMounts.shared
            if mounts.verifiedLocation(mapping) != nil {
                access.more.append(FileCommand(title: "在访达中打开", icon: "finder", key: "openMount") { mounts.openInFinder(mapping) })
                access.more.append(FileCommand(title: "在本机终端打开卷", icon: "terminal", key: "mountTerminal") {
                    mounts.withLocation(mapping) { browser.systemTerminalCommand($0).perform() }
                })
                access.more.append(FileCommand(title: "复制本机卷路径", icon: "link", key: "mountPath") {
                    mounts.withLocation(mapping) { browser.copyPaths([$0]) }
                })
            }
            if mounts.canEject(mapping) {
                access.last.append(FileCommand(title: "推出", icon: "eject", key: "eject") { mounts.release(mapping) })
            } else if mounts.verifiedLocation(mapping) == nil {
                access.more.append(FileCommand(title: "挂载系统卷", icon: "externaldrive", key: "mount",
                    reason: mounts.mountIssue(mapping)) { mounts.mount(mapping) })
            }
        }
        return access
    }

    private func editRemote(_ id: UUID?) {
        browser.library.preferencesSection = .remote
        browser.library.editingRemoteMaps = true
        browser.library.selectedRemoteMapID = id
        if id == nil { browser.library.newRemoteMapRequest += 1 }
        openSettings()
    }

    @ViewBuilder
    private var resourceLibraries: some View {
        section(SidebarSection.libraries.title)
        ForEach(browser.library.resourceLibraries) { library in
            row(library.name, icon: "books.vertical", selected: browser.pane.resourceLibraryID == library.id) {
                browser.openResourceLibrary(library)
            }
            .contextMenu { ConfiguredMenuActions(browser: browser, object: .resourceLibrary, defaults: browser.resourceLibraryMenu(library)) }
            .modifier(KeyboardContextMenu { browser.configuredMenu(.resourceLibrary, defaults: browser.resourceLibraryMenu(library)) })
        }
        row("新建资料库…", icon: "plus", selected: false) { browser.editResourceLibrary() }
    }

    @ViewBuilder
    private var networkVolumes: some View {
        if !browser.library.networkVolumes.isEmpty {
            section(SidebarSection.network.title)
            ForEach(browser.library.networkVolumes) { volume in
                locationRow(volume, title: volume.volume?.name ?? volume.name, icon: "network")
                    .contextMenu { ConfiguredMenuActions(browser: browser, object: .location, defaults: browser.volumeMenu(volume, network: true)) }
                    .modifier(KeyboardContextMenu { browser.configuredMenu(.location, defaults: browser.volumeMenu(volume, network: true)) })
            }
        }
    }

    @ViewBuilder
    private var cloudLocations: some View {
        if !browser.library.cloudLocations.isEmpty {
            section(SidebarSection.cloud.title)
            ForEach(browser.library.cloudLocations) { folder in
                locationRow(folder, title: folder.url.path == CloudLocations.iCloudDrive.path ? "iCloud Drive" : folder.name,
                            icon: "icloud")
                    .modifier(DirectoryNodeMenu(browser: browser, url: folder.url))
            }
        }
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 13).padding(.bottom, 3).padding(.leading, 9)
    }

    private func row(_ title: String, icon: String, selected: Bool, detail: String? = nil,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
            } icon: {
                Image(systemName: icon).foregroundStyle(selected ? theme.accentColor : .secondary)
                    .frame(width: 16)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(selected ? theme.selectionColor() : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .focusable()
        .onKeyPress(.rightArrow) { browser.focus(.files); return .handled }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func locationRow(_ item: LocationReference, title: String? = nil, icon: String) -> some View {
        let url = item.availableURL
        let readOnly = url.map { url in
            if let mount = SMBMount.covering(url) { return mount.readOnly }
            return (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
        } == true
        let interrupted = item.volume?.smbURL != nil &&
            item.volume.map { browser.library.interruptedNetworkMounts.contains($0.root.path) } == true
        let detail = url == nil ? "离线" : [interrupted ? "连接中断" : nil, readOnly ? "只读" : nil].compactMap { $0 }.joined(separator: " · ")
        return row(title ?? item.name, icon: icon, selected: url?.path != nil && browser.pane.directory?.path == url?.path,
                   detail: detail.isEmpty ? nil : detail) {
            browser.openLocation(item)
        }
        .help(item.url.path)
    }

}

extension Browser {
    private func locationMenu(_ item: LocationReference) -> MenuParts {
        guard let url = item.availableURL else {
            return MenuParts(primary: [FileCommand(title: "检查连接", icon: "arrow.clockwise", key: "refresh") {
                self.openLocation(item)
            }])
        }
        return directoryNodeCommands(url, in: pane)
    }

    var quickAccessControls: MenuParts {
        let add = FileCommand(title: "增加文件夹…", icon: "folder.badge.plus", key: "addQuickAccess") {
            self.library.chooseQuickAccessFolder(startingAt: self.pane.directory)
        }
        let restore = library.quickAccessItems.filter(library.isQuickAccessHidden).map { item in
            FileCommand(title: "取消隐藏「\(item.name)」", icon: "eye", key: "showQuickAccess." + item.id) {
                self.library.setQuickAccessHidden(false, item: item)
            }
        }
        return MenuParts(primary: [add] + restore)
    }

    func quickAccessMenu(_ item: QuickAccessItem) -> MenuParts {
        var parts: MenuParts
        switch item.destination {
        case .recentFiles: parts = MenuParts(primary: [])
        case .pin(let pin): parts = locationMenu(pin)
        case .standardDirectory(let url): parts = directoryNodeCommands(url, in: pane)
        }
        let up = library.quickAccessNeighbor(of: item.id, offset: -1)
        let down = library.quickAccessNeighbor(of: item.id, offset: 1)
        parts.last = [
            FileCommand(title: "上移", icon: "arrow.up", key: "up", reason: up == nil ? "已在最前" : nil) {
                if let up { self.library.moveQuickAccess(item.id, beside: up, after: false) }
            },
            FileCommand(title: "下移", icon: "arrow.down", key: "down", reason: down == nil ? "已在最后" : nil) {
                if let down { self.library.moveQuickAccess(item.id, beside: down, after: true) }
            },
            FileCommand(title: item.pin == nil ? "隐藏" : "移除", icon: item.pin == nil ? "eye.slash" : "pin.slash", key: "unpin") {
                if let pin = item.pin { self.library.removeQuickAccessFolder(pin) }
                else { self.library.setQuickAccessHidden(true, item: item) }
            }
        ] + quickAccessControls.primary
        return parts
    }

    func volumeMenu(_ volume: LocationReference, network: Bool = false) -> MenuParts {
        var parts = locationMenu(volume)
        if let url = volume.availableURL, url.path != "/" {
            let reference = FileReference(url, follow: true)
            parts.last.append(FileCommand(title: "推出", icon: "eject", key: "eject") { self.eject(reference) })
        }
        if network {
            if let server = volume.volume?.smbURL {
                parts.primary.append(FileCommand(title: "在系统中连接", icon: "network", key: "reconnect") { NSWorkspace.shared.open(server) })
            }
            if volume.availableURL == nil {
                parts.last.append(FileCommand(title: "移除离线入口", icon: "minus.circle", key: "removeOffline") {
                    self.library.networkVolumes.removeAll { $0.id == volume.id }
                })
            }
        }
        return parts
    }

    private func eject(_ reference: FileReference) {
        do {
            let url = try reference.resolve()
            let volume = try VolumeReference(url)
            let jobs = self.operations.activeTransfers(on: volume)
            if !jobs.isEmpty {
                let list = jobs.map { "\($0.kind.title) \($0.items.count) 项 → \($0.target.name)" }.joined(separator: "\n")
                showError("「\(volume.name)」仍有传输任务", "\(list)\n\n请等待任务结束，或在任务中心取消后再推出。")
                return
            }
            try NSWorkspace.shared.unmountAndEjectDevice(at: url)
        } catch { showError("无法推出磁盘", error.localizedDescription) }
    }
}

struct DirectoryNodeMenu: ViewModifier {
    let browser: Browser
    let url: URL
    var pane: Pane?

    private var parts: MenuParts {
        browser.directoryNodeCommands(url, in: pane ?? browser.pane)
    }

    var actions: some View {
        ConfiguredMenuActions(browser: browser, object: .directory, defaults: parts)
    }

    func body(content: Content) -> some View {
        content.contextMenu { actions }
            .modifier(KeyboardContextMenu {
                if let pane { browser.activate(pane) }
                return browser.configuredMenu(.directory, defaults: parts)
            })
    }

}

private struct TreeBranch: View {
    let url: URL
    var treeRoot = false
    var title: String?
    let browser: Browser
    @State private var expanded = false
    @State private var children: [FileEntry] = []
    @State private var error: String?
    @State private var loading = false
    @State private var revision = 0
    @State private var watcher: DirectoryEvents?

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if loading { ProgressView().controlSize(.small).padding(4) }
            if error != nil {
                Button("选择位置授权…") { browser.grantLocation() }
                    .font(.caption).help(error ?? "")
            }
            ForEach(children) { item in TreeBranch(url: item.url, browser: browser) }
        } label: {
            Button { browser.go(url) } label: {
                Label(title ?? (treeRoot ? "个人目录" : url.lastPathComponent), systemImage: "folder")
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .focusable()
            .help(url.path)
            .modifier(DirectoryNodeMenu(browser: browser, url: url))
        }
        .padding(.vertical, 3).padding(.leading, 4)
        .onChange(of: expanded) { _, value in
            watcher = value ? DirectoryEvents(path: url.path) { revision += 1 } : nil
        }
        .task(id: TreeQuery(expanded: expanded, hidden: browser.settings.hidden, revision: revision)) {
            guard expanded else { return }
            if children.isEmpty { loading = true }
            defer { loading = false }
            let url = url
            let hidden = browser.settings.hidden
            let result = await Task.detached(priority: .userInitiated) {
                Result { try DirectoryReader.entries(in: url, showHidden: hidden).filter(\.browsable) }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let entries):
                children = DirectorySort.name.order(entries, ascending: true)
                error = nil
            case .failure(let problem):
                children = []
                error = problem.localizedDescription
            }
        }
    }

    private struct TreeQuery: Equatable {
        let expanded: Bool
        let hidden: Bool
        let revision: Int
    }
}
