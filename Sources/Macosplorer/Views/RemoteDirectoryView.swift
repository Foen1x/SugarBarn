import FileCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct RemoteDirectoryView: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    let browser: Browser
    @Bindable var pane: Pane
    let location: RemoteLocation
    @Environment(\.openSettings) private var openSettings
    @FocusState private var focussed: Bool
    @State private var loading = false
    @State private var message: String?

    private var mapping: RemoteMapping? { pane.remoteMapping }
    private var sessions: RemoteSessions { .shared }
    private var status: RemoteSessions.Status { sessions.status[location.mappingID] ?? .idle }
    private var rows: [RemoteDirectoryEntry] {
        pane.visibleRemoteRows(showHidden: browser.settings.hidden).sorted { lhs, rhs in
            if lhs.attributes.directory != rhs.attributes.directory { return lhs.attributes.directory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if loading { ProgressView().controlSize(.small) }
                Text(status.label).lineLimit(1).help(status.label)
                if mapping?.readOnly == true { Text("只读") }
                if let refreshed = pane.remoteRefreshTimes[location] {
                    Text("刷新于 " + refreshed.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("上传文件…") { browser.chooseUpload(to: location) }
                    .disabled(!status.online || mapping?.readOnly != false)
                if let mapping, browser.library.sshConnections.first(where: { $0.id == mapping.connectionID })?.permitsLegacySCP == true {
                    Button("旧 SCP…") { browser.legacySCPRequest = mapping }
                }
                Button(status.online ? "刷新" : "连接") { connect() }.disabled(loading || mapping?.enabled != true)
                if status == .needsAuthentication || status == .changedIdentity {
                    Button("核对认证和主机身份…", action: editConnection)
                } else if !status.online || message != nil { Button("更换远程目录…", action: edit) }
            }
            .font(.caption).padding(.horizontal, 8).frame(height: 30)
            Divider()
            if let message {
                Text(message).font(.caption).textSelection(.enabled).foregroundStyle(.secondary).padding(8)
            }
            if mapping == nil {
                ContentUnavailableView("映射已移除", systemImage: "network.slash")
            } else if rows.isEmpty && !loading, message == nil {
                ContentUnavailableView(status.online ? "目录没有可显示的项目" : "远程目录未连接", systemImage: "folder")
                    .contextMenu {
                        let (object, commands) = remoteMenu([])
                        ConfiguredMenuActions(browser: browser, object: object, defaults: commands)
                    }
                    .focusable()
                    .modifier(KeyboardContextMenu {
                        let (object, commands) = remoteMenu([])
                        return browser.configuredMenu(object, defaults: commands)
                    })
            } else {
                Table(rows, selection: $pane.remoteSelection) {
                    TableColumn("名称") { item in
                        Label {
                            Text(item.name)
                        } icon: {
                            let fileIcons = browser.selectedFileIconTheme
                            if fileIcons == .system || item.attributes.symbolicLink {
                                Image(systemName: item.attributes.directory ? "folder" : item.attributes.symbolicLink ? "link" : "doc")
                            } else {
                                Image(nsImage: IconCache.icon(path: item.path.absolute, directory: item.attributes.directory,
                                                              theme: fileIcons, light: colorScheme == .light))
                                    .resizable().scaledToFit().frame(width: 17, height: 17)
                            }
                        }
                            .lineLimit(1).truncationMode(.middle)
                            .onDrag { RemoteDragSession.begin(dragPayload(item)) }
                    }
                    TableColumn("大小") { item in
                        if let size = item.attributes.size, !item.attributes.directory {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
                        }
                    }.width(86)
                    TableColumn("修改时间") { item in
                        if let date = item.attributes.modified { Text(date.formatted(date: .numeric, time: .shortened)) }
                    }.width(115)
                }
                .focused($focussed)
                .scrollContentBackground(theme == .standard ? .automatic : .hidden)
                .simultaneousGesture(TapGesture().onEnded { browser.activate(pane) })
                .contextMenu(forSelectionType: RemotePath.self) { selected in
                    let (object, defaults) = remoteMenu(selected)
                    ConfiguredMenuActions(browser: browser, object: object, defaults: defaults)
                } primaryAction: { selected in
                    if selected.count == 1, let first = rows.first(where: { selected.contains($0.id) }) {
                        if first.attributes.directory { open(first) }
                        else if first.attributes.regularFile { browser.previewRemote(first, from: location) }
                    }
                }
                .modifier(KeyboardContextMenu {
                    browser.activate(pane)
                    let (object, defaults) = remoteMenu(pane.remoteSelection)
                    return browser.configuredMenu(object, defaults: defaults)
                })
            }
        }
        .onChange(of: pane.focusRequest) { _, _ in focussed = true }
        .onDrop(of: [UTType.fileURL], delegate: RemoteTransferDrop(browser: browser, pane: pane, location: location))
        .background(ContextPaneActivation { browser.activate(pane) })
        .onChange(of: pane.remoteSelection) { _, _ in
            if !pane.remoteSelection.isEmpty { browser.activate(pane) }
        }
        .task(id: Reload(pane.id, location, pane.remoteRevision, sessions.revisions[location.mappingID, default: 0])) { await load() }
    }

    private func remoteMenu(_ selection: Set<RemotePath>) -> (MenuObject, MenuParts) {
        browser.remoteContextCommands(pane: pane, location: location, selection: selection)
    }

    private func dragPayload(_ item: RemoteDirectoryEntry) -> RemoteDrag {
        let selection = pane.remoteSelection.contains(item.path) ? rows.filter { pane.remoteSelection.contains($0.path) } : [item]
        return RemoteDrag(location: location, paths: selection.map(\.path), entries: selection,
                          peer: mapping.flatMap { RemoteSessions.shared.endpoint(for: $0)?.peer }, mappingRoot: mapping?.remoteRoot)
    }

    private func connect() {
        guard let mapping else { return }
        Task {
            loading = true
            do {
                _ = try await sessions.connect(mapping, reason: .explicit)
                pane.reload()
            } catch {
                self.message = error.localizedDescription
            }
            loading = false
        }
    }

    private func load() async {
        guard mapping != nil else { return }
        loading = true
        message = nil
        defer { if !Task.isCancelled { loading = false } }
        do {
            let contents = try await sessions.directory(location)
            guard pane.remoteLocation == location, !Task.isCancelled else { return }
            pane.showRemoteContents(contents, at: location)
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }

    private func open(_ row: RemoteDirectoryEntry) {
        browser.openRemoteDirectory(row, at: location, in: pane)
    }

    private func edit() {
        browser.library.preferencesSection = .remote
        browser.library.editingRemoteMaps = true
        browser.library.selectedRemoteMapID = location.mappingID
        openSettings()
    }

    private func editConnection() {
        browser.library.preferencesSection = .remote
        browser.library.editingRemoteMaps = false
        browser.library.selectedSSHConnectionID = mapping?.connectionID
        openSettings()
    }

    private struct Reload: Hashable {
        let paneID: UUID
        let location: RemoteLocation
        let pane: Int
        let session: Int
        init(_ paneID: UUID, _ location: RemoteLocation, _ pane: Int, _ session: Int) {
            self.paneID = paneID
            self.location = location
            self.pane = pane
            self.session = session
        }
    }
}

struct RemotePairingSheet: View {
    let browser: Browser
    let request: RemotePairingRequest
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            switch request.choice {
            case .address(let mappings, let path, let paneID, let navigation):
                Text("选择远程映射").font(.title2)
                Text(path.absolute).font(.caption).textSelection(.enabled)
                ForEach(mappings) { mapping in
                    Button(mapping.name) {
                        dismiss()
                        browser.openRemoteAddress(path, mapping: mapping, paneID: paneID, navigation: navigation)
                    }
                }
            case .mappings(let mappings, let local, let tabID, let sourcePaneID):
                Text("选择远程映射").font(.title2)
                Text(local.path).font(.caption).textSelection(.enabled)
                ForEach(mappings) { mapping in
                    Button {
                        dismiss()
                        DispatchQueue.main.async { browser.openPairedRemote(mapping, local: local, tabID: tabID, sourcePaneID: sourcePaneID) }
                    } label: {
                        VStack(alignment: .leading) {
                            Text(mapping.name)
                            Text((try? mapping.remotePath(for: local))?.absolute ?? mapping.remoteRoot.absolute)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            case .missing(let mapping, let wanted, let parent, let tabID, let sourcePaneID, let restriction):
                Text("对应的远程目录不存在").font(.title2)
                Text(wanted.absolute).textSelection(.enabled)
                Button("打开最近存在的父目录") {
                    dismiss()
                    browser.showRemotePair(mapping, path: parent, tabID: tabID, sourcePaneID: sourcePaneID)
                }
                Text(parent.absolute).font(.caption).textSelection(.enabled)
                if let restriction {
                    Text(restriction).font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("创建并打开对应目录") {
                        dismiss()
                        browser.createRemotePair(mapping, wanted: wanted, startingAt: parent, tabID: tabID, sourcePaneID: sourcePaneID)
                    }
                }
            case .localMissing(let wanted, let parent, let root, let mapping, let source, let tabID, let sourcePaneID):
                Text("对应的本机目录不存在").font(.title2)
                Text(wanted.path).textSelection(.enabled)
                Text(parent.location.url.path).font(.caption).textSelection(.enabled)
                Button("打开最近存在的父目录") {
                    dismiss()
                    if let directory = try? parent.resolve() { browser.showLocalPair(directory, tabID: tabID, sourcePaneID: sourcePaneID) }
                    else { showError("无法打开本机目录", "父目录在预览后已变更") }
                }
                if parent.location.availableURL.map(browser.canWrite) == true {
                    Button("创建并打开对应目录") {
                        dismiss()
                        browser.createLocalPair(wanted, parent: parent, root: root, mapping: mapping, source: source,
                                                tabID: tabID, sourcePaneID: sourcePaneID)
                    }
                } else {
                    Text("本机目标只读或离线").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 510)
    }
}
