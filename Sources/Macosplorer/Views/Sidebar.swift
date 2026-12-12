import AppKit
import FileCore
import SwiftUI

struct Sidebar: View {
    let browser: Browser
    @FocusState private var navigationFocused: Bool
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let _ = browser.library.volumeRevision
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                row("主页", icon: "house", selected: browser.pane.isHome) { browser.navigate(nil) }
                section("快速访问")
                ForEach(browser.library.standardDirectories, id: \.0) { title, url, icon in
                    row(title, icon: icon, selected: browser.pane.directory?.path == url.path) { browser.go(url) }
                        .modifier(DirectoryNodeMenu(browser: browser, url: url))
                }
                ForEach(browser.library.pins) { pin in
                    locationRow(pin, icon: "pin")
                        .contextMenu { ConfiguredMenuActions(browser: browser, object: .location, defaults: browser.pinMenu(pin)) }
                        .modifier(KeyboardContextMenu { browser.configuredMenu(.location, defaults: browser.pinMenu(pin)) })
                }
                if !browser.library.smartFolders.isEmpty {
                    section("智能文件夹")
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
                resourceLibraries
                remoteLocations
                section("目录树")
                TreeBranch(url: FileManager.default.homeDirectoryForCurrentUser, treeRoot: true, browser: browser)
                ForEach(browser.library.knownVolumes) { volume in
                    if let root = volume.availableURL {
                        TreeBranch(url: root, title: volume.volume?.name ?? volume.name, browser: browser)
                    }
                }
                systemLocations
                section("位置")
                ForEach(browser.library.knownVolumes) { volume in
                    locationRow(volume, title: volume.volume?.name ?? volume.name, icon: "externaldrive")
                        .contextMenu { ConfiguredMenuActions(browser: browser, object: .location, defaults: browser.volumeMenu(volume)) }
                        .modifier(KeyboardContextMenu { browser.configuredMenu(.location, defaults: browser.volumeMenu(volume)) })
                }
            }
            .padding(10)
        }
        .focusSection()
        .background(.regularMaterial)
        .accessibilityLabel("文件导航")
        .onChange(of: browser.sidebarFocus) { _, _ in navigationFocused = true }
    }

    @ViewBuilder
    private var remoteLocations: some View {
        HStack {
            section("远程位置")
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
        section("项目资料库")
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
    private var systemLocations: some View {
        if !browser.library.networkVolumes.isEmpty {
            section("网络卷")
            ForEach(browser.library.networkVolumes) { volume in
                locationRow(volume, title: volume.volume?.name ?? volume.name, icon: "network")
                    .contextMenu { ConfiguredMenuActions(browser: browser, object: .location, defaults: browser.volumeMenu(volume, network: true)) }
                    .modifier(KeyboardContextMenu { browser.configuredMenu(.location, defaults: browser.volumeMenu(volume, network: true)) })
            }
        }
        if !browser.library.cloudLocations.isEmpty {
            section("云目录")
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
                Image(systemName: icon).foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(width: 16)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .focusable()
        .modifier(SidebarInitialFocus(active: title == "主页", focus: $navigationFocused))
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

    func pinMenu(_ pin: LocationReference) -> MenuParts {
        var parts = locationMenu(pin)
        parts.last = [
            FileCommand(title: "上移", icon: "arrow.up", key: "up", reason: canMovePin(pin, by: -1) ? nil : "已在最前") { self.movePin(pin, by: -1) },
            FileCommand(title: "下移", icon: "arrow.down", key: "down", reason: canMovePin(pin, by: 1) ? nil : "已在最后") { self.movePin(pin, by: 1) },
            FileCommand(title: "取消固定", icon: "pin.slash", key: "unpin") { self.library.pins.removeAll { $0.id == pin.id } }
        ]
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

    private func canMovePin(_ pin: LocationReference, by delta: Int) -> Bool {
        guard let index = self.library.pins.firstIndex(where: { $0.id == pin.id }) else { return false }
        return self.library.pins.indices.contains(index + delta)
    }

    private func movePin(_ pin: LocationReference, by delta: Int) {
        guard canMovePin(pin, by: delta), let index = self.library.pins.firstIndex(where: { $0.id == pin.id }) else { return }
        self.library.pins.swapAt(index, index + delta)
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

private struct SidebarInitialFocus: ViewModifier {
    let active: Bool
    let focus: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if active { content.focused(focus) } else { content }
    }
}
