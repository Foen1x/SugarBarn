import AppKit
import FileCore

struct QuickAccessItem: Identifiable {
    enum Destination {
        case recentFiles
        case standardDirectory(URL)
        case pin(LocationReference)
    }

    let id: String
    let name: String
    let icon: String
    let destination: Destination

    var url: URL? {
        switch destination {
        case .recentFiles: nil
        case .standardDirectory(let url): url
        case .pin(let pin): pin.url
        }
    }

    var pin: LocationReference? {
        if case .pin(let pin) = destination { return pin }
        return nil
    }
}

extension Library {
    var quickAccessItems: [QuickAccessItem] {
        let recent = QuickAccessItem(id: "recentFiles", name: "最近访问", icon: "clock", destination: .recentFiles)
        let builtIn = standardDirectories.map { name, url, icon in
            QuickAccessItem(id: "standard." + icon, name: name, icon: icon, destination: .standardDirectory(url))
        }
        let paths = Set(builtIn.compactMap { $0.url?.resolvingSymlinksInPath().path })
        let custom = pins.filter { !paths.contains($0.url.resolvingSymlinksInPath().path) }.map {
            QuickAccessItem(id: $0.id, name: $0.name, icon: "pin", destination: .pin($0))
        }
        let all = [recent] + builtIn + custom
        let savedOrder = settings.quickAccessOrder ?? []
        let order = savedOrder.contains(recent.id) ? savedOrder : [recent.id] + savedOrder
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var placed = Set<String>()
        return (order + all.map(\.id)).compactMap { id in
            guard let item = byID[id], placed.insert(id).inserted else { return nil }
            return item
        }
    }

    var visibleQuickAccessItems: [QuickAccessItem] {
        quickAccessItems.filter { !isQuickAccessHidden($0) }
    }

    func isQuickAccessHidden(_ item: QuickAccessItem) -> Bool {
        item.pin == nil && settings.hiddenQuickAccess?.contains(item.id) == true
    }

    func setQuickAccessHidden(_ hidden: Bool, item: QuickAccessItem) {
        guard item.pin == nil else { return }
        var ids = settings.hiddenQuickAccess ?? []
        if hidden { ids.insert(item.id) } else { ids.remove(item.id) }
        settings.hiddenQuickAccess = ids
    }

    func addQuickAccessFolder(_ url: URL, beside target: String? = nil, after: Bool = false) {
        guard url.isFileURL else { return }
        let path = url.resolvingSymlinksInPath()
        guard (try? FileEntry(path))?.browsable == true else { return }
        if let existing = quickAccessItems.first(where: { $0.url?.resolvingSymlinksInPath().path == path.path }) {
            setQuickAccessHidden(false, item: existing)
            if target != nil { moveQuickAccess(existing.id, beside: target, after: after) }
            return
        }
        pins.append(LocationReference(path))
        if target != nil { moveQuickAccess(path.path, beside: target, after: after) }
    }

    func removeQuickAccessFolder(_ pin: LocationReference) {
        pins.removeAll { $0.id == pin.id }
        var updated = settings
        updated.quickAccessOrder?.removeAll { $0 == pin.id }
        updated.sidebarItemIcons?.removeValue(forKey: SidebarIconItem.quickAccessID(pin.id))
        if updated.sidebarItemIcons?.isEmpty == true { updated.sidebarItemIcons = nil }
        settings = updated
    }

    func followMovedQuickAccessFolders(_ moves: [(from: URL, to: URL)]) {
        guard !pins.isEmpty, !moves.isEmpty else { return }
        let paths = moves.map { move in
            let parent = move.from.deletingLastPathComponent().resolvingSymlinksInPath()
            return (from: parent.pathComponents + [move.from.lastPathComponent], to: move.to.resolvingSymlinksInPath())
        }
        var replacements: [String: LocationReference] = [:]
        for pin in pins {
            let components = pin.url.pathComponents
            guard let move = paths.filter({ components.starts(with: $0.from) }).max(by: { $0.from.count < $1.from.count }) else { continue }
            let updated = components.dropFirst(move.from.count).reduce(move.to) { url, component in
                url.appendingPathComponent(component, isDirectory: true)
            }
            if updated.path != pin.id { replacements[pin.id] = LocationReference(updated) }
        }
        guard !replacements.isEmpty else { return }

        var updated = settings
        var icons = settings.sidebarItemIcons ?? [:]
        let movedIcons = pins.compactMap { pin -> (String, [String: String])? in
            guard let destination = replacements[pin.id],
                  let themes = icons.removeValue(forKey: SidebarIconItem.quickAccessID(pin.id)) else { return nil }
            return (SidebarIconItem.quickAccessID(destination.id), themes)
        }
        for (key, themes) in movedIcons { icons[key, default: [:]].merge(themes) { existing, _ in existing } }
        updated.sidebarItemIcons = icons.isEmpty ? nil : icons
        var ordered = Set<String>()
        updated.quickAccessOrder = updated.quickAccessOrder?.compactMap { id in
            let newID = replacements[id]?.id ?? id
            return ordered.insert(newID).inserted ? newID : nil
        }
        var seen = Set<String>()
        pins = pins.map { replacements[$0.id] ?? $0 }.filter { seen.insert($0.id).inserted }
        settings = updated
    }

    func moveQuickAccess(_ id: String, beside target: String?, after: Bool) {
        var order = quickAccessItems.map(\.id)
        guard id != target, let source = order.firstIndex(of: id) else { return }
        order.remove(at: source)
        let index: Int
        if let target {
            guard let destination = order.firstIndex(of: target) else { return }
            index = after ? destination + 1 : destination
        } else {
            index = order.endIndex
        }
        order.insert(id, at: index)
        settings.quickAccessOrder = order
    }

    func quickAccessNeighbor(of id: String, offset: Int) -> String? {
        let visible = visibleQuickAccessItems
        guard let index = visible.firstIndex(where: { $0.id == id }), visible.indices.contains(index + offset) else { return nil }
        return visible[index + offset].id
    }

    func chooseQuickAccessFolder(startingAt directory: URL?) {
        let panel = NSOpenPanel()
        panel.title = "增加到快速访问"
        panel.prompt = "增加"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = directory ?? FileManager.default.homeDirectoryForCurrentUser
        if panel.runModal() == .OK {
            for url in panel.urls { addQuickAccessFolder(url) }
        }
    }
}
