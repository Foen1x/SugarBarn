import AppKit
import CoreTransferable
import FileCore
import UniformTypeIdentifiers

struct RemoteDrag: Codable, Transferable {
    var id = UUID()
    let location: RemoteLocation
    let paths: [RemotePath]
    var entries: [RemoteDirectoryEntry]? = nil
    var peer: SSHPeer? = nil
    var mappingRoot: RemotePath? = nil

    static let type = UTType(exportedAs: "app.tangorai.sugarbarn.remote-files")
    static let pasteboardType = NSPasteboard.PasteboardType(type.identifier)
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: type)
    }
}

extension Browser {
    func remoteContextCommands(pane: Pane, location: RemoteLocation, selection: Set<RemotePath>) -> (MenuObject, MenuParts) {
        let mapping = pane.remoteMapping
        let sessions = RemoteSessions.shared
        let selected = pane.remoteRows.sorted { $0.path.absolute < $1.path.absolute }.filter { selection.contains($0.path) }
        let addressPaths = selected.isEmpty ? [location.path] : selected.map(\.path)
        let single = selected.count == 1 ? selected.first : nil
        let directory = single?.attributes.directory == true
        let access = sessions.status[location.mappingID]?.online == true ? nil : "远程位置未连接"
        let write = access ?? (mapping?.readOnly == true ? "远程映射为只读" : nil)
        let endpoint = mapping.flatMap { sessions.endpoint(for: $0) }
        let other = pane === tab.left ? tab.right : tab.left
        let paired = tab.split && other?.directory != nil
            ? remoteTransferCommand(.copy, source: pane, opposite: other, entries: [], remoteEntries: selected)?.identified("download") : nil
        var primary: [FileCommand] = [
            paired ?? .init(title: "下载到本机…", icon: "arrow.down.to.line", key: "download",
                  reason: access ?? downloadSelectionIssue(selected, kind: .copy)) {
                self.chooseDownload(selected, from: location)
            },
            .init(title: "复制 SCP 地址", icon: "link", key: "scpAddress", reason: endpoint == nil ? "当前没有可用的远程地址" : nil) {
                if let endpoint { self.copyRemoteAddresses("scp", selected: Set(addressPaths), endpoint: endpoint) }
            },
            .init(title: "复制 SFTP URL", icon: "link", key: "sftpAddress", reason: endpoint == nil ? "当前没有可用的远程地址" : nil) {
                if let endpoint { self.copyRemoteAddresses("sftp", selected: Set(addressPaths), endpoint: endpoint) }
            },
            .init(title: "获取信息", icon: "info.circle", key: "info", reason: single == nil ? "请选择一个项目" : nil) {
                if let single { self.showRemoteInfo(single, mapping: mapping) }
            }
        ]
        var more: [FileCommand] = [
            .init(title: "复制远程绝对路径", icon: "doc.on.doc", key: "path") {
                self.copyText(addressPaths.map(\.absolute).joined(separator: "\n"))
            }
        ]
        if let mapping, RemoteMounts.shared.verifiedLocation(mapping) != nil, !selected.isEmpty,
           selected.allSatisfy({ $0.path.relative(to: mapping.remoteRoot) != nil }) {
            more.append(FileCommand(title: "复制本机卷路径", icon: "externaldrive", key: "mountPath") {
                RemoteMounts.shared.copyItemPaths(selected.map(\.path), mapping: mapping, copy: self.copyPaths)
            })
        }
        if let single {
            if directory {
                let folder = RemoteLocation(mappingID: location.mappingID, path: single.path, independent: location.independent)
                primary.insert(FileCommand(title: "打开", icon: "folder", key: "open", reason: access) { self.openRemoteDirectory(single, at: location, in: pane) }, at: 0)
                primary.append(self.remoteTerminalCommand(at: folder))
                more.append(FileCommand(title: "上传到此目录…", icon: "arrow.up.to.line", key: "upload", reason: write) { self.chooseUpload(to: folder) })
            } else if single.attributes.regularFile {
                more.append(FileCommand(title: "快速查看", icon: "eye", key: "preview", reason: access) { self.previewRemote(single, from: location) })
            }
            more.append(FileCommand(title: "重命名…", icon: "pencil", key: "rename", reason: write) { self.renameRemote(single, in: location) })
        }
        let trash = FileCommand(title: "移入废纸篓", icon: "trash", key: "trash", reason: "远程服务器未提供废纸篓") {}
        return (directory ? .remoteFolder : .remoteFile, MenuParts(primary: primary, more: more, last: [trash]))
    }

    private func copyRemoteAddresses(_ scheme: String, selected: Set<RemotePath>, endpoint: SSHResolvedEndpoint) {
        let addresses = selected.sorted { $0.absolute < $1.absolute }.compactMap { RemoteAddress.url(scheme: scheme, endpoint: endpoint, path: $0) }
        if !addresses.isEmpty { copyText(addresses.joined(separator: "\n")) }
    }

    func openRemoteDirectory(_ row: RemoteDirectoryEntry, at location: RemoteLocation, in pane: Pane) {
        guard pane.remoteLocation == location, RemoteSessions.shared.status[location.mappingID]?.online == true, row.attributes.directory else { return }
        activate(pane)
        let independent = pane.remoteMapping.map { row.path.relative(to: $0.remoteRoot) == nil } == true
        navigateRemote(RemoteLocation(mappingID: location.mappingID, path: row.path,
                                             independent: independent ? true : nil), in: pane)
    }

    func showRemoteInfo(_ item: RemoteDirectoryEntry, mapping: RemoteMapping?) {
        var lines = [item.path.absolute]
        if let mapping, let endpoint = RemoteSessions.shared.endpoint(for: mapping) { lines.insert(endpoint.label, at: 0) }
        if let length = item.attributes.size, !item.attributes.directory {
            lines.append(ByteCountFormatter.string(fromByteCount: Int64(clamping: length), countStyle: .file))
        }
        if let mtime = item.attributes.modified { lines.append(mtime.formatted()) }
        if let mode = item.attributes.permissions { lines.append(String(mode & 0o7777, radix: 8)) }
        let alert = NSAlert()
        alert.messageText = item.name
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    func renameRemote(_ item: RemoteDirectoryEntry, in location: RemoteLocation) {
        guard let mapping = library.remoteMappings.first(where: { $0.id == location.mappingID }), !mapping.readOnly,
              item.path.parent() == location.path else { return }
        let alert = NSAlert()
        alert.messageText = "重命名远程项目"
        alert.informativeText = item.path.absolute
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        field.stringValue = item.name
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "重命名")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn, field.stringValue != item.name else { return }
        do {
            let target = try location.path.appending(field.stringValue)
            Task {
                do {
                    let transport = try await RemoteSessions.shared.connect(mapping, reason: .access)
                    let revision = RemoteSessions.shared.revisions[mapping.id, default: 0]
                    try await Task.detached {
                        let flag = CancellationFlag()
                        if location.independent != true {
                            try RemoteSessions.verifyRoot(of: location.path, mapping: mapping, transport: transport, cancel: flag)
                        }
                        guard try transport.client.attributes(of: item.path, cancel: flag) == item.attributes else {
                            throw FileProblem("远程项目已变更，请刷新后重试。")
                        }
                        try await RemoteSessions.shared.verifyWriteAccess(mapping, transport: transport, revision: revision)
                        try transport.client.publish(item.path, as: target, replacing: false, cancel: flag)
                    }.value
                    var change = DirectoryChange()
                    change.remoteParentsByConnection[mapping.connectionID] = [location.path]
                    DirectoryChanges.shared.submit(change)
                } catch { showError("无法重命名远程项目", error.localizedDescription) }
            }
        } catch { showError("无法重命名远程项目", error.localizedDescription) }
    }

    func previewRemote(_ item: RemoteDirectoryEntry, from location: RemoteLocation) {
        guard item.attributes.regularFile, item.path.parent() == location.path,
              let mapping = library.remoteMappings.first(where: { $0.id == location.mappingID }) else { return }
        Task {
            do {
                let transport = try await RemoteSessions.shared.connect(mapping, reason: .access)
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SugarBarn-preview-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let file = directory.appendingPathComponent(try FileOperations.validatedName(item.name))
                do {
                    _ = try await Task.detached {
                        let flag = CancellationFlag()
                        if location.independent != true {
                            try RemoteSessions.verifyRoot(of: location.path, mapping: mapping, transport: transport, cancel: flag)
                        }
                        return try SFTPFileTransfer.download(item.path, expected: item.attributes, to: file, from: transport.client,
                                                             allowResume: false, cancel: flag)
                    }.value
                    try self.showRemotePreview(FileEntry(file), removing: directory)
                } catch {
                    try? FileManager.default.removeItem(at: directory)
                    throw error
                }
            } catch { showError("无法预览远程文件", error.localizedDescription) }
        }
    }
    func remoteTransferCommand(_ kind: TransferKind, source: Pane, opposite: Pane?, entries: [FileEntry],
                               remoteEntries: [RemoteDirectoryEntry]? = nil) -> FileCommand? {
        let key = kind == .copy ? "copyAcross" : "moveAcross"
        let hint = kind == .copy ? "⌥⌘C" : "⌥⌘M"
        let side = source === tab.left ? "右侧" : "左侧"
        let tabID = tab.id
        if let location = source.remoteLocation {
            let files = remoteEntries ?? source.remoteRows.filter { source.remoteSelection.contains($0.path) }
            let destination = opposite?.directory
            let target = destination.map { FileReference($0, follow: true) }
            let mapping = source.remoteMapping
            let reason: String?
            if kind == .move, mapping?.readOnly == true { reason = "远程来源为只读" }
            else if mapping.map({ RemoteSessions.shared.status[$0.id]?.online != true }) != false { reason = "远程位置未连接" }
            else if destination == nil { reason = "需要另一侧的本机目录" }
            else if opposite?.writable != true { reason = "本机目标只读或无写入权限" }
            else { reason = downloadSelectionIssue(files, kind: kind) }
            let label = destination.map { $0.lastPathComponent == location.path.name
                ? $0.deletingLastPathComponent().lastPathComponent + "/" + $0.lastPathComponent : $0.lastPathComponent }
            let title = (kind == .copy ? "下载到" : "移动到") + (opposite == nil ? "本机" : side) + (label.map { " · " + $0 } ?? "")
            return FileCommand(title: title, icon: "arrow.down.to.line", hint: hint, key: key,
                               reason: reason, detail: destination?.path) {
                do {
                    guard self.tab.id == tabID, self.tab.split, source.remoteLocation == location, let target,
                          opposite?.directory?.path == target.location.url.path else { throw FileProblem("来源或目标窗格已变更。") }
                    self.activate(source)
                    self.enqueueDownload(files, from: location, to: try target.resolve(), kind: kind)
                } catch { showError("无法开始下载", error.localizedDescription) }
            }
        }
        if let location = opposite?.remoteLocation {
            let mapping = opposite?.remoteMapping
            let reason: String?
            if mapping?.readOnly == true { reason = "远程目标为只读" }
            else if mapping.map({ RemoteSessions.shared.status[$0.id]?.online != true }) != false { reason = "远程目标未连接" }
            else if entries.isEmpty { reason = "请先选择本机文件" }
            else if entries.contains(where: { $0.isDirectory || $0.isLink }) { reason = "请选择可上传的普通文件" }
            else if kind == .move { reason = writeIssue(entries) }
            else { reason = nil }
            let host = mapping.flatMap { RemoteSessions.shared.endpoint(for: $0)?.host } ?? mapping?.name
            let title = (kind == .copy ? "上传到 " : "移动到 ") + (host ?? "远程位置") + " · " + location.path.name
            return FileCommand(title: title, icon: "arrow.up.to.line", hint: hint, key: key,
                               reason: reason, detail: location.path.absolute) {
                guard self.tab.id == tabID, self.tab.split, opposite?.remoteLocation == location else {
                    showError("无法开始上传", "目标窗格已变更。")
                    return
                }
                guard self.check(entries) else { return }
                self.enqueueUpload(entries.map(\.url), to: location, kind: kind)
            }
        }
        return nil
    }

    @discardableResult
    func enqueueUpload(_ sources: [URL], to destination: RemoteLocation, kind: TransferKind = .copy,
                       dragSources: [String: FileReference] = [:]) -> Bool {
        do {
            guard let mapping = library.remoteMappings.first(where: { $0.id == destination.mappingID && $0.enabled }),
                  !mapping.readOnly, let endpoint = RemoteSessions.shared.endpoint(for: mapping) else {
                throw FileProblem("远程目标未连接或只读。")
            }
            let tasks = try sources.map { source in
                let reference = dragSources[source.path]
                if !dragSources.isEmpty, reference == nil {
                    throw FileProblem("拖动的本机选区已变化 · " + source.path)
                }
                let identity = try uploadSourceIdentity(source, kind: kind, reference: reference)
                return RemoteFileTask(mappingID: mapping.id, connectionID: mapping.connectionID, connectionPeer: endpoint.peer,
                    mappingRoot: mapping.remoteRoot, direction: .upload, kind: kind,
                    local: LocationReference(source), localDirectory: try FileIdentity(source.deletingLastPathComponent(), follow: true),
                    remote: try destination.path.appending(source.lastPathComponent), scope: destination, localSourceVersion: identity)
            }
            try RemoteTransfers.shared.add(tasks)
            if !tasks.isEmpty { operations.notice = OperationNotice(title: "已将 \(tasks.count) 项加入远程任务") }
            return !tasks.isEmpty
        } catch {
            showError("无法排队上传", error.localizedDescription)
            return false
        }
    }

    func uploadSourceIdentity(_ source: URL, kind: TransferKind, reference: FileReference?) throws -> FileIdentity {
        let identity = try FileIdentity(source)
        try reference?.verify(source)
        guard identity.mode & 0o170000 == 0o100000 else { throw FileProblem("请选择普通文件 · " + source.path) }
        if kind == .move, !canWrite(source.deletingLastPathComponent()) {
            throw FileProblem("本机来源目录只读 · " + source.path)
        }
        return identity
    }

    func remoteDropIssue(_ payload: RemoteDrag, kind: TransferKind) -> String? {
        guard let mapping = library.remoteMappings.first(where: { $0.id == payload.location.mappingID && $0.enabled }),
              let endpoint = RemoteSessions.shared.endpoint(for: mapping) else { return "远程来源未连接" }
        guard payload.peer == endpoint.peer, payload.mappingRoot == mapping.remoteRoot else { return "远程来源端点或映射已变更" }
        if kind == .move, mapping.readOnly { return "远程来源为只读" }
        return downloadSelectionIssue(payload.entries ?? [], kind: kind)
    }

    func downloadSelectionIssue(_ entries: [RemoteDirectoryEntry], kind: TransferKind) -> String? {
        if entries.isEmpty { return "请先选择远程项目" }
        if kind == .move && entries.contains(where: { $0.attributes.directory }) {
            return "远程目录支持下载副本"
        }
        if entries.contains(where: { !$0.attributes.regularFile && !$0.attributes.directory }) {
            return "请选择可下载的文件或目录"
        }
        return nil
    }

    @discardableResult
    func enqueueDownload(_ entries: [RemoteDirectoryEntry], from source: RemoteLocation, to directory: URL, kind: TransferKind = .copy) -> Bool {
        do {
            if let issue = downloadSelectionIssue(entries, kind: kind) { throw FileProblem(issue) }
            guard let mapping = library.remoteMappings.first(where: { $0.id == source.mappingID && $0.enabled }),
                  let endpoint = RemoteSessions.shared.endpoint(for: mapping),
                  kind == .copy || !mapping.readOnly, canWrite(directory) else {
                throw FileProblem("远程来源或本机目标当前不可用。")
            }
            let identity = try FileIdentity(directory, follow: true)
            let tasks = try entries.map { entry in
                guard entry.path.parent() == source.path else { throw FileProblem("远程来源已变化。") }
                return RemoteFileTask(mappingID: mapping.id, connectionID: mapping.connectionID, connectionPeer: endpoint.peer,
                    mappingRoot: mapping.remoteRoot, direction: .download, kind: kind,
                    local: LocationReference(directory), localDirectory: identity, remote: entry.path, scope: source,
                    remoteSourceVersion: entry.attributes)
            }
            try RemoteTransfers.shared.add(tasks)
            if !tasks.isEmpty { operations.notice = OperationNotice(title: "已将 \(tasks.count) 项加入远程任务") }
            return !tasks.isEmpty
        } catch {
            showError("无法排队下载", error.localizedDescription)
            return false
        }
    }

    func chooseUpload(to location: RemoteLocation) {
        let dialog = NSOpenPanel()
        dialog.canChooseFiles = true
        dialog.canChooseDirectories = false
        dialog.allowsMultipleSelection = true
        if dialog.runModal() == .OK { enqueueUpload(dialog.urls, to: location) }
    }

    func chooseDownload(_ entries: [RemoteDirectoryEntry], from location: RemoteLocation) {
        guard !entries.isEmpty else { return }
        let dialog = NSOpenPanel()
        dialog.canChooseFiles = false
        dialog.canChooseDirectories = true
        dialog.title = "选择本机下载目录"
        dialog.prompt = "下载"
        if dialog.runModal() == .OK, let url = dialog.url { enqueueDownload(entries, from: location, to: url) }
    }

    func requestRemoteDisconnect(_ mapping: RemoteMapping) {
        RemoteMounts.shared.release(mapping)
    }
}
