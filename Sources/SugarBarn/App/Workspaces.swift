import FileCore
import Foundation

extension Browser {
    func currentNamedLayout(in recorded: WorkspaceSnapshot) -> WorkspaceSnapshot {
        guard let id = recorded.namedID else { return recorded }
        var current = recorded
        if let active = library.namedWorkspaces.first(where: { $0.id == id }) {
            current.moduleLayout = active.snapshot.moduleLayout
        } else {
            current.namedID = nil
        }
        return current
    }

    func workspaceSnapshot() -> WorkspaceSnapshot {
        WorkspaceSnapshot(tabs: tabs.map(snapshot), active: tabs.firstIndex { $0.id == activeID } ?? 0,
                          namedID: workspaceID, moduleLayout: workspaceModules == .productDefault ? nil : workspaceModules)
    }

    func restoreWorkspace(_ snapshot: WorkspaceSnapshot) {
        guard !snapshot.tabs.isEmpty else { return }
        for tab in tabs { tab.setVisible(false, now: .now) }
        tabs = snapshot.tabs.map(restoredTab)
        for tab in tabs {
            tab.left.useGlobalSort()
            tab.right?.useGlobalSort()
        }
        activeID = tabs[tabs.indices.contains(snapshot.active) ? snapshot.active : 0].id
        workspaceID = snapshot.namedID
        updateTabActivity()
        installWorkspaceModules(snapshot.moduleLayout ?? .productDefault, clearTransient: true)
    }

    func openWorkspace(_ workspace: NamedWorkspace) {
        restoreWorkspace(workspace.snapshot)
        workspaceID = workspace.id
        RemoteSessions.shared.restoreWorkspace(workspace.id)
        showingWorkspaces = false
        focusOrReport(.files)
        saveWorkspace()
    }

    func saveNamedWorkspace(_ name: String, replacing id: UUID? = nil) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !library.namedWorkspaces.contains(where: {
            $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
        }) else { return }

        let previous = library.namedWorkspaces.first { $0.id == id }
        let identifier = id ?? UUID()
        var snapshot = workspaceSnapshot()
        snapshot.namedID = identifier
        if let previous, previous.id == workspaceID {
            snapshot.moduleLayout = previous.snapshot.moduleLayout
        }
        let workspace = NamedWorkspace(id: identifier, name: name, snapshot: snapshot, menuOverrides: previous?.menuOverrides,
                                       toolbarOverride: previous?.toolbarOverride)
        if let index = library.namedWorkspaces.firstIndex(where: { $0.id == workspace.id }) {
            library.namedWorkspaces[index] = workspace
        } else {
            library.namedWorkspaces.append(workspace)
        }
        workspaceID = workspace.id
        saveWorkspace()
    }

    func removeWorkspace(_ id: UUID) {
        library.namedWorkspaces.removeAll { $0.id == id }
        if workspaceID == id {
            workspaceID = nil
            saveWorkspace()
        }
    }
}

extension Pane {
    var viewSnapshot: PaneViewSnapshot {
        PaneViewSnapshot(mode: viewMode, sort: sort, ascending: ascending, grouping: grouping,
                         visibleColumns: visibleColumns, widths: columnWidths, usesDefaultColumns: columnOverride == nil,
                         sortsByRecentAccess: isRecentFiles ? sortsByRecentAccess : nil, sortColumn: sortColumn,
                         directoryTreeOrder: directoryTreeOrder == DirectoryTreeOrder() ? nil : directoryTreeOrder,
                         listLayout: listLayout, thumbnailScale: thumbnailScale)
    }

    func restoreView(_ snapshot: PaneViewSnapshot) {
        viewMode = snapshot.mode == .icons ? .details : snapshot.mode
        listLayout = snapshot.listLayout ?? (snapshot.mode == .icons ? .icons : .details)
        thumbnailScale = snapshot.thumbnailScale ?? .two
        if let column = snapshot.sortColumn { setSort(column: column, ascending: snapshot.ascending) }
        else { setSort(snapshot.sort, ascending: snapshot.ascending, byRecentAccess: snapshot.sortsByRecentAccess ?? true) }
        directoryTreeOrder = snapshot.directoryTreeOrder ?? DirectoryTreeOrder()
        setGrouping(snapshot.grouping)
        let inherits = snapshot.usesDefaultColumns ?? (snapshot.visibleColumns == DetailColumn.defaultColumns)
        columnOverride = inherits ? nil : snapshot.visibleColumns.intersection(DetailColumn.optionalColumns)
        columnWidths = snapshot.widths.filter { $0.value.isFinite && $0.value > 0 }
    }
}
