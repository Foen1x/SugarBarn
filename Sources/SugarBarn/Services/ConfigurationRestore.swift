import FileCore
import Foundation
import ServiceManagement

@MainActor
extension Library {
    func configurationBackup() -> ConfigurationBackup {
        ConfigurationBackup(general: settings, pins: pins, favorites: favorites, smartFolders: smartFolders,
                            resourceLibraries: resourceLibraries, namedWorkspaces: namedWorkspaces, archivePresets: archivePresets,
                            toolbar: toolbarLayout, menus: menuLayouts, sshConnections: sshConnections,
                            remoteMappings: remoteMappings, remoteActions: remoteActions, proxy: AppNetworkProxy.settings,
                            launchAtLogin: LoginItem.requested(SMAppService.mainApp.status))
    }

    func restoreConfiguration(_ data: Data) throws -> [String] {
        let previous = configurationBackup()
        let imported = try ConfigurationBackup.decode(data, over: previous)
        var next = imported.configuration
        var notices = imported.notices

        try next.validateReferences(changing: imported.fields)
        let previousConnections = Dictionary(previous.sshConnections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in next.sshConnections.indices {
            var connection = next.sshConnections[index]
            if let local = previousConnections[connection.id], connection.hasSameCredentialTarget(as: local) {
                connection.credentialID = local.credentialID
                connection.credentialEndpoint = local.credentialEndpoint
            }
            if connection != previousConnections[connection.id] {
                connection = try connection.normalized()
                if connection.authentication == .key, connection.identityFile == nil {
                    throw FileProblem("连接「\(connection.name)」缺少 SSH 私钥路径。")
                }
                if connection.authentication == .password, connection.credentialID == nil {
                    notices.append("SSH 连接「\(connection.name)」可能需要重新输入密码。")
                }
            }
            next.sshConnections[index] = connection
        }

        let proxy = try AppNetworkProxy.prepareImport(next.proxy, replacing: previous.proxy)
        if let notice = proxy?.notice { notices.append(notice) }
        let connectionIDs = Set(previous.sshConnections.filter { !next.sshConnections.contains($0) }.map(\.id))
        let remotesChanged = next.sshConnections != previous.sshConnections || next.remoteMappings != previous.remoteMappings
        for mapping in previous.remoteMappings {
            let mappingChanged = connectionIDs.contains(mapping.connectionID) || !next.remoteMappings.contains(mapping)
            guard mappingChanged || proxy?.changesSettings == true else { continue }
            if !RemoteTransfers.shared.activeTasks(in: mapping.id).isEmpty {
                throw FileProblem("请先结束「\(mapping.name)」正在进行的传输，再导入配置。")
            }
            if mappingChanged, let issue = RemoteMounts.shared.editIssue(mapping) {
                throw FileProblem("无法修改「\(mapping.name)」 · \(issue)")
            }
        }

        notices += next.unavailableResources(in: imported.fields)
        // All validation and the proxy encoding finish before applying the settings and notifying their consumers.
        if imported.fields.contains(.general) { settings = next.general }
        if pins != next.pins { pins = next.pins }
        if favorites != next.favorites { favorites = next.favorites }
        if smartFolders != next.smartFolders { smartFolders = next.smartFolders }
        if resourceLibraries != next.resourceLibraries { resourceLibraries = next.resourceLibraries }
        if imported.fields.contains(.namedWorkspaces) { namedWorkspaces = next.namedWorkspaces }
        if imported.fields.contains(.archivePresets) { archivePresets = next.archivePresets }
        if toolbarLayout != next.toolbar { toolbarLayout = next.toolbar }
        if menuLayouts != next.menus { menuLayouts = next.menus }
        if sshConnections != next.sshConnections { sshConnections = next.sshConnections }
        if remoteMappings != next.remoteMappings { remoteMappings = next.remoteMappings }
        if remoteActions != next.remoteActions { remoteActions = next.remoteActions }
        if remotesChanged { importedRemoteRevision += 1 }
        if let proxy {
            AppNetworkProxy.applyImport(proxy)
            importedProxyRevision += 1
        }

        if imported.includesLoginItem {
            do {
                try LoginItem.setRequested(next.launchAtLogin)
                if SMAppService.mainApp.status == .requiresApproval {
                    notices.append("请在系统设置中批准 SugarBarn 登录时打开。")
                }
            } catch {
                notices.append("登录时打开未能应用 · \(error.localizedDescription)")
            }
            importedLoginItemRevision += 1
        }
        return notices
    }
}

@MainActor
enum LoginItem {
    static func requested(_ status: SMAppService.Status) -> Bool {
        status == .enabled || status == .requiresApproval
    }

    static func setRequested(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        guard requested(service.status) != enabled else { return }
        if enabled { try service.register() }
        else { try service.unregister() }
    }
}

private extension SSHConnection {
    func hasSameCredentialTarget(as previous: SSHConnection) -> Bool {
        guard source == previous.source, authentication == previous.authentication else { return false }
        switch source {
        case .openSSH: return alias == previous.alias
        case .direct: return host.lowercased() == previous.host.lowercased() && port == previous.port && account == previous.account
        }
    }
}

extension ConfigurationBackup {
    func validateReferences(changing fields: Set<CodingKeys> = Set(CodingKeys.allCases)) throws {
        if fields.contains(.sshConnections) { try validateIDs(sshConnections, label: "SSH 连接") }
        if fields.contains(.remoteMappings) { try validateIDs(remoteMappings, label: "远程映射") }
        if fields.contains(.remoteActions) { try validateIDs(remoteActions, label: "远程动作") }
        if fields.contains(.resourceLibraries) { try validateIDs(resourceLibraries, label: "项目资料库") }
        if fields.contains(.smartFolders) { try validateIDs(smartFolders, label: "搜索结果集") }
        if fields.contains(.archivePresets) { try validateIDs(archivePresets, label: "压缩预设") }
        if fields.contains(.namedWorkspaces) { try validateIDs(namedWorkspaces, label: "命名工作区") }
        for workspace in namedWorkspaces where fields.contains(.namedWorkspaces) {
            let snapshot = workspace.snapshot
            guard snapshot.tabs.indices.contains(snapshot.active) else {
                throw FileProblem("工作区「\(workspace.name)」的活动标签无效。")
            }
        }
        guard !fields.isDisjoint(with: [.remoteMappings, .sshConnections, .namedWorkspaces]) else { return }
        let connections = Set(sshConnections.map(\.id))
        let workspaces = Set(namedWorkspaces.map(\.id))
        for mapping in remoteMappings {
            guard connections.contains(mapping.connectionID) else {
                throw FileProblem("远程映射「\(mapping.name)」缺少对应的 SSH 连接。")
            }
            if mapping.trigger == .workspace, !workspaces.contains(where: { $0 == mapping.triggerWorkspaceID }) {
                throw FileProblem("远程映射「\(mapping.name)」缺少触发连接的命名工作区。")
            }
            if mapping.mount != nil { _ = try RemoteMountTarget(mapping: mapping) }
        }
    }

    private func validateIDs<T: Identifiable>(_ values: [T], label: String) throws {
        let ids = Set(values.map(\.id))
        guard ids.count == values.count else { throw FileProblem("\(label)包含重复标识。") }
    }

    @MainActor
    fileprivate func unavailableResources(in fields: Set<CodingKeys>) -> [String] {
        let fileManager = FileManager.default
        var locations: [LocationReference] = []
        var paths: [URL] = []
        if fields.contains(.pins) { locations += pins }
        if fields.contains(.favorites) { locations += favorites }
        if fields.contains(.smartFolders) { locations += smartFolders.map(\.root) }
        if fields.contains(.resourceLibraries) { locations += resourceLibraries.flatMap(\.members) }
        if fields.contains(.archivePresets) { locations += archivePresets.map(\.target) }
        if fields.contains(.remoteMappings) {
            locations += remoteMappings.compactMap(\.localRoot)
            paths += remoteMappings.compactMap { $0.mount?.mountPoint }
        }
        if fields.contains(.sshConnections) { paths += sshConnections.compactMap(\.identityFile) }
        if fields.contains(.general) {
            locations += [general.startupFolder, general.newTabFolder].compactMap { $0 }
            paths += [general.externalDiffTool].compactMap { $0 }
        }
        if fields.contains(.remoteActions) { locations += remoteActions.flatMap(\.steps).map(\.local) }
        if fields.contains(.namedWorkspaces) {
            let tabs = namedWorkspaces.flatMap { $0.snapshot.tabs }
            locations += tabs.flatMap { [$0.left, $0.right, $0.leftBrowseRoot, $0.rightBrowseRoot].compactMap { $0 } }
        }

        var unavailable = Set<String>()
        for location in locations {
            if location.availableURL.map({ fileManager.fileExists(atPath: $0.path) }) != true {
                unavailable.insert(location.url.path)
            }
        }
        for url in paths {
            if !url.isFileURL || !fileManager.fileExists(atPath: url.path) { unavailable.insert(url.path) }
        }

        var notices = unavailable.sorted().map { "找不到本机路径 \($0)。" }
        let theme = general.selectedFileIconTheme
        if fields.contains(.general), FileIconThemeStore.shared.selection(theme) != theme {
            notices.append("本机缺少文件图标主题「\(theme.rawValue)」，已使用默认主题显示。")
        }
        guard !fields.isDisjoint(with: [.remoteActions, .remoteMappings, .sshConnections]) else { return notices }
        let mappings = Dictionary(remoteMappings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for action in remoteActions where action.steps.contains(where: { step in
            guard let mapping = mappings[step.mappingID], mapping.enabled,
                  mapping.connectionID == step.connectionID, mapping.remoteRoot == step.root else { return true }
            return (try? FileIdentity(step.local.availableURL ?? step.local.url).sameObject(as: step.localDirectory)) != true
        }) {
            notices.append("远程动作「\(action.name)」的映射或本机目录已变化，需重新保存后使用。")
        }
        return notices
    }
}
