import Foundation

/// The sheet never owns a command or its captured selection.
struct MenuPreviewItem {
    var key: String?
    var title: String
    var hint = ""
    var reason: String?
    var destructive = false

    @MainActor
    init(_ command: FileCommand) {
        key = command.key
        title = command.title
        hint = command.hint
        reason = command.reason
        destructive = command.destructive
    }

    init(key: String, count: Int, readOnly: Bool, split: Bool, remote: Bool) {
        self.key = key
        title = menuCommandName(key)
        if count > 1 && ["copy", "cut"].contains(key) { title += " \(count) 项" }
        destructive = key == "trash"
        if remote && key == "trash" { reason = "远程服务器未提供废纸篓" }
        else if !split && ["copyAcross", "moveAcross"].contains(key) { reason = "需要双窗格" }
        else if readOnly && ["rename", "trash", "cut", "moveAcross", "paste", "folder", "text", "upload"].contains(key) {
            reason = remote ? "远程映射为只读" : "来源只读或无写入权限"
        }
    }
}

typealias PreviewMenu = MenuSections<MenuPreviewItem>

struct MenuScenario {
    var object: MenuObject
    var readOnly = false
    var split = false
    var count: Int { object == .selection ? 3 : object == .background ? 0 : 1 }
    var remote: Bool { object == .remoteFile || object == .remoteFolder }

    var parts: PreviewMenu {
        if object == .location {
            let sample = MenuScenario(object: .directory, readOnly: readOnly, split: split).parts
            let primary = sample.primary.filter { !["copyAcross", "moveAcross"].contains($0.key ?? "") }
            let more = ["paste", "pin", "terminal", "compress", "info", "finderInfo", "systemTerminal"].map {
                MenuPreviewItem(key: $0, count: 1, readOnly: readOnly, split: split, remote: false)
            }
            return PreviewMenu(primary: primary, more: more)
        }
        var parts = PreviewMenu(primary: [])
        for placement in object.defaults {
            let key = placement.id
            if key == "mountPath" || key == "sort.location" || key == "extract" { continue }
            if object == .searchResult && ["paste", "newTab", "otherPane", "terminal", "systemTerminal", "pin"].contains(key) { continue }
            let item = MenuPreviewItem(key: key, count: count, readOnly: readOnly, split: split, remote: remote)
            if ["trash", "defaultColumns", "resetColumns"].contains(key) { parts.last.append(item) }
            else if placement.section == .primary { parts.primary.append(item) }
            else { parts.more.append(item) }
        }
        parts.optional = object.optionalTools.map { MenuPreviewItem(key: $0, count: count, readOnly: readOnly, split: split, remote: remote) }
        return parts
    }
}

extension MenuObject {
    func placements(stored: [MenuPlacement]?, scene: PreviewMenu?) -> [MenuPlacement] {
        var entries = stored ?? []
        if let scene {
            // Quick Access builds these actions from the current hidden items.
            // Leave them in the live preview without creating new overrides.
            func placement(_ item: MenuPreviewItem, _ section: MenuSection) -> MenuPlacement? {
                guard let key = item.key, key != "addQuickAccess", !key.hasPrefix("showQuickAccess.") else { return nil }
                return MenuPlacement(id: key, section: section)
            }
            entries += (scene.primary + scene.last).compactMap { placement($0, .primary) }
            entries += scene.more.compactMap { placement($0, .more) }
        }
        entries += defaults
        entries += optionalTools.map { MenuPlacement(id: $0, section: .hidden) }
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard seen.insert(entry.id).inserted else { return nil }
            return .init(id: entry.id, section: fixedSection(for: entry.id) ?? entry.section)
        }
    }
}
