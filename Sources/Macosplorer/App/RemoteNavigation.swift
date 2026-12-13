import FileCore
import Foundation

struct RemotePairingRequest: Identifiable {
    enum Choice {
        case mappings([RemoteMapping], local: URL, tabID: UUID, sourcePaneID: UUID)
        case address([RemoteMapping], RemotePath, paneID: UUID, navigation: Int)
        case missing(RemoteMapping, wanted: RemotePath, parent: RemotePath, tabID: UUID, sourcePaneID: UUID, writeRestriction: String?)
        case localMissing(URL, parent: FileReference, root: FileReference, mapping: RemoteMapping, source: RemoteLocation,
                          tabID: UUID, sourcePaneID: UUID)
    }

    let id = UUID()
    let choice: Choice
}

extension Browser {
    func refreshRemoteRoots(from previous: [RemoteMapping], to current: [RemoteMapping]) {
        let changedRoots = previous.compactMap { old in current.first { $0.id == old.id && $0.remoteRoot != old.remoteRoot } }
        guard !changedRoots.isEmpty else { return }
        for pane in tabs.flatMap({ [$0.left, $0.right].compactMap { $0 } }) {
            if let remote = pane.remoteLocation, remote.independent != true,
               let mapping = changedRoots.first(where: { $0.id == remote.mappingID }) {
                navigateRemote(RemoteLocation(mappingID: mapping.id, path: mapping.remoteRoot), in: pane, directly: true)
            }
        }
    }

    func navigateRemote(_ location: RemoteLocation, in target: Pane? = nil, directly: Bool = false) {
        if directly, let mapping = library.remoteMappings.first(where: { $0.id == location.mappingID }) {
            RemoteSessions.shared.prepare(mapping, reason: .access)
        }
        (target ?? pane).navigate(remote: location)
        if target == nil { focus(.files) }
        saveWorkspace()
    }

    func openRemoteMapping(_ mapping: RemoteMapping, inNewTab: Bool = false) {
        let location = RemoteLocation(mappingID: mapping.id, path: mapping.remoteRoot)
        if inNewTab {
            RemoteSessions.shared.prepare(mapping, reason: .access)
            openTab(at: Pane.HistoryLocation(remote: location))
        } else {
            navigateRemote(location, directly: true)
        }
    }

    func handleRemoteAddress(_ address: String) async throws -> Bool {
        if address.hasPrefix("/"), let location = pane.remoteLocation {
            let path = try RemotePath(address)
            if path == location.path { return true }
            guard let mapping = pane.remoteMapping else { throw FileProblem("远程映射已移除。") }
            navigateRemote(RemoteLocation(mappingID: location.mappingID, path: path,
                independent: path.relative(to: mapping.remoteRoot) == nil ? true : nil), directly: true)
            return true
        }
        guard !address.hasPrefix("/"), !address.hasPrefix("~"),
              address.lowercased().hasPrefix("sftp://") || address.lowercased().hasPrefix("scp://") || address.contains(":/") else { return false }
        let requested = try RemoteAddress(address)
        let target = pane
        let navigation = target.scrollRequest
        let candidates = library.remoteMappings.filter(\.enabled)
        let connections = library.sshConnections
        let flag = CancellationFlag()
        let matches = await withTaskCancellationHandler {
            await Task.detached {
                let connectionIDs = Set(candidates.map(\.connectionID))
                let matchingIDs = Set(connections.filter { connection in
                    guard !flag.isCancelled, connectionIDs.contains(connection.id),
                          let endpoint = try? connection.resolve(cancel: flag) else { return false }
                        return requested.matches(connection: connection, endpoint: endpoint)
                }.map(\.id))
                return candidates.filter { matchingIDs.contains($0.connectionID) }
            }.value
        } onCancel: { flag.cancel() }
        try Task.checkCancellation()
        guard pane === target, target.scrollRequest == navigation else { throw CancellationError() }
        let current = matches.filter { mapping in
            library.remoteMappings.contains(mapping) && connections.contains { connection in
                connection.id == mapping.connectionID && library.sshConnections.contains(connection)
            }
        }
        guard !current.isEmpty else { throw FileProblem("找不到可用的远程映射，请在「设置 → 远程位置」检查配置。") }
        let contained = current.filter { requested.path.relative(to: $0.remoteRoot) != nil }
        let depth = contained.map { $0.remoteRoot.components.count }.max()
        let nearest = depth.map { maxDepth in contained.filter { $0.remoteRoot.components.count == maxDepth } } ?? current
        if nearest.count == 1, let mapping = nearest.first {
            openRemoteAddress(requested.path, mapping: mapping, paneID: target.id, navigation: navigation)
        } else {
            remotePairingRequest = RemotePairingRequest(choice: .address(nearest, requested.path, paneID: target.id, navigation: navigation))
        }
        return true
    }

    func openRemoteAddress(_ path: RemotePath, mapping: RemoteMapping, paneID: UUID, navigation: Int? = nil) {
        guard mapping.enabled, library.remoteMappings.contains(mapping),
              let target = tabs.lazy.flatMap({ [$0.left, $0.right].compactMap { $0 } }).first(where: { $0.id == paneID }),
              navigation == nil || (pane === target && target.scrollRequest == navigation),
              target.remoteLocation?.mappingID != mapping.id || target.remoteLocation?.path != path else { return }
        navigateRemote(RemoteLocation(mappingID: mapping.id, path: path,
                                      independent: path.relative(to: mapping.remoteRoot) == nil ? true : nil), in: target, directly: true)
    }

    func pairRemoteCommand() -> FileCommand {
        let tabID = tab.id
        let sourcePaneID = pane.id
        if let location = pane.remoteLocation, let mapping = pane.remoteMapping {
            let target = mapping.localPath(for: location.path)
            return FileCommand(title: "打开对应本机目录", icon: "rectangle.split.2x1",
                               reason: target == nil ? "映射没有可用的本机配对目录" : nil) {
                if let target, let root = mapping.localRoot?.availableURL {
                    self.openPairedLocal(target, root: root, mapping: mapping, source: location, tabID: tabID, sourcePaneID: sourcePaneID)
                }
            }
        }
        let selected = pane.selected
        let local = selected.count == 1 && selected[0].browsable ? selected[0].url : pane.directory
        let matches = local.map { RemoteMapping.deepestMatches(library.remoteMappings, containing: $0) } ?? []
        return FileCommand(title: "打开对应远程目录", icon: "rectangle.split.2x1",
                           reason: matches.isEmpty ? "当前位置没有匹配的远程映射" : nil) {
            guard let local else { return }
            if matches.count == 1 { self.openPairedRemote(matches[0], local: local, tabID: tabID, sourcePaneID: sourcePaneID) }
            else { self.remotePairingRequest = RemotePairingRequest(choice: .mappings(matches, local: local, tabID: tabID, sourcePaneID: sourcePaneID)) }
        }
    }

    func openPairedRemote(_ mapping: RemoteMapping, local: URL, tabID: UUID, sourcePaneID: UUID) {
        guard library.remoteMappings.contains(mapping), let wanted = try? mapping.remotePath(for: local) else { return }
        Task {
            if mapping.trigger == .manual, RemoteSessions.shared.status[mapping.id]?.online != true {
                showError("远程映射需要连接", "该映射设为仅手动，请从右键菜单选择连接。")
                return
            }
            do {
                let transport = try await RemoteSessions.shared.connect(mapping, reason: .access)
                let (parent, restriction) = try await Task.detached {
                    let parent = try Self.nearestRemoteDirectory(wanted, in: mapping, transport: transport)
                    if parent == wanted { return (parent, nil as String?) }
                    if mapping.readOnly { return (parent, "映射为只读") }
                    return (parent, try transport.client.directoryWriteRestriction(parent, cancel: CancellationFlag()))
                }.value
                if parent == wanted {
                    self.showRemotePair(mapping, path: wanted, tabID: tabID, sourcePaneID: sourcePaneID)
                } else {
                    self.remotePairingRequest = RemotePairingRequest(choice: .missing(mapping, wanted: wanted, parent: parent,
                        tabID: tabID, sourcePaneID: sourcePaneID, writeRestriction: restriction))
                }
            } catch { showError("无法打开对应远程目录", error.localizedDescription) }
        }
    }

    func showRemotePair(_ mapping: RemoteMapping, path: RemotePath, tabID: UUID, sourcePaneID: UUID) {
        guard library.remoteMappings.contains(mapping), let target = pairingTarget(tabID: tabID, sourcePaneID: sourcePaneID) else { return }
        navigateRemote(RemoteLocation(mappingID: mapping.id, path: path), in: target)
    }

    func createRemotePair(_ mapping: RemoteMapping, wanted: RemotePath, startingAt parent: RemotePath, tabID: UUID, sourcePaneID: UUID) {
        guard !mapping.readOnly, library.remoteMappings.contains(mapping) else { return }
        Task {
            do {
                let transport = try await RemoteSessions.shared.connect(mapping, reason: .access)
                let components = wanted.relative(to: parent) ?? []
                let revision = RemoteSessions.shared.revisions[mapping.id, default: 0]
                var current = parent
                for component in components {
                    try RemoteSessions.shared.verifyWriteAccess(mapping, transport: transport, revision: revision)
                    let base = current
                    let child = try base.appending(component)
                    try await Task.detached {
                        let cancel = CancellationFlag()
                        try RemoteSessions.verifyRoot(of: base, mapping: mapping, transport: transport, cancel: cancel)
                        do { try transport.client.checkDirectory(child, cancel: cancel) }
                        catch let failure as SFTPStatus where failure.code == 2 {
                            if let issue = try transport.client.directoryWriteRestriction(base, cancel: cancel) {
                                throw FileProblem(issue)
                            }
                            try await RemoteSessions.shared.verifyWriteAccess(mapping, transport: transport, revision: revision)
                            try transport.client.createDirectory(child, cancel: cancel)
                        }
                    }.value
                    current = child
                }
                self.showRemotePair(mapping, path: wanted, tabID: tabID, sourcePaneID: sourcePaneID)
            } catch { showError("无法创建对应目录", error.localizedDescription) }
        }
    }

    private func openPairedLocal(_ target: URL, root: URL, mapping: RemoteMapping, source: RemoteLocation,
                                 tabID: UUID, sourcePaneID: UUID) {
        guard matchesLocalPairSource(mapping, source: source, tabID: tabID, paneID: sourcePaneID) else { return }
        var available = target
        while (try? FileIdentity(available, follow: true).directory) != true, available.path != root.path {
            available.deleteLastPathComponent()
        }
        guard (try? FileIdentity(available, follow: true).directory) == true,
              available.pathComponents.starts(with: root.pathComponents) else { return }
        if available != target {
            remotePairingRequest = RemotePairingRequest(choice: .localMissing(target, parent: FileReference(available, follow: true),
                root: FileReference(root, follow: true), mapping: mapping, source: source, tabID: tabID, sourcePaneID: sourcePaneID))
            return
        }
        showLocalPair(target, tabID: tabID, sourcePaneID: sourcePaneID)
    }

    private func matchesLocalPairSource(_ mapping: RemoteMapping, source: RemoteLocation, tabID: UUID, paneID: UUID) -> Bool {
        guard tab.id == tabID, mapping.enabled, library.remoteMappings.contains(mapping) else { return false }
        return [tab.left, tab.right].compactMap { $0 }.contains { $0.id == paneID && $0.remoteLocation == source }
    }

    func createLocalPair(_ target: URL, parent: FileReference, root: FileReference, mapping: RemoteMapping,
                         source: RemoteLocation, tabID: UUID, sourcePaneID: UUID) {
        Task {
            do {
                guard matchesLocalPairSource(mapping, source: source, tabID: tabID, paneID: sourcePaneID) else {
                    throw FileProblem("原远程映射或来源窗格已改变")
                }
                let base = try parent.resolve()
                guard canWrite(base) else { throw FileProblem("本机目标只读") }
                let folder = try await FileWorker.run {
                    let rootURL = try root.resolve().resolvingSymlinksInPath()
                    let rootComponents = rootURL.pathComponents
                    let baseComponents = try parent.resolve().resolvingSymlinksInPath().pathComponents
                    let path = target.standardizedFileURL.pathComponents
                    let original = parent.location.url.standardizedFileURL.pathComponents
                    guard baseComponents.starts(with: rootComponents), path.starts(with: original), path.count > original.count else {
                        throw FileProblem("对应路径超出本机映射根目录")
                    }
                    return try FileOperations.createDirectories(below: parent, components: Array(path.dropFirst(original.count)))
                }
                showLocalPair(folder, tabID: tabID, sourcePaneID: sourcePaneID)
            } catch { showError("无法创建对应本机目录", error.localizedDescription) }
        }
    }

    func showLocalPair(_ target: URL, tabID: UUID, sourcePaneID: UUID) {
        guard (try? FileIdentity(target, follow: true).directory) == true else { return }
        if let pane = pairingTarget(tabID: tabID, sourcePaneID: sourcePaneID) {
            navigate(LocationReference(target), in: pane, focusFiles: false)
        }
    }

    private func pairingTarget(tabID: UUID, sourcePaneID: UUID) -> Pane? {
        guard tab.id == tabID, tab.left.id == sourcePaneID || tab.right?.id == sourcePaneID else { return nil }
        if !tab.split {
            guard tab.left.id == sourcePaneID else { return nil }
            toggleSplit()
        }
        return tab.left.id == sourcePaneID ? tab.right : tab.left
    }

    private nonisolated static func nearestRemoteDirectory(_ wanted: RemotePath, in mapping: RemoteMapping,
                                                            transport: RemoteTransport) throws -> RemotePath {
        let flag = CancellationFlag()
        var current = wanted
        while true {
            do {
                try RemoteSessions.verifyRoot(of: current, mapping: mapping, transport: transport, cancel: flag)
                try transport.client.checkDirectory(current, cancel: flag)
                return current
            } catch let error as SFTPStatus where error.code == 2 {
                guard let parent = current.parent(), parent.relative(to: mapping.remoteRoot) != nil else { throw error }
                current = parent
            }
        }
    }
}
