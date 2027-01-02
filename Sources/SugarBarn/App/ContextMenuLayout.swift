import SwiftUI

enum MenuObject: String, Codable, CaseIterable, Identifiable {
    case file = "单文件", directory = "文件夹及目录树", selection = "多选", background = "空白处"
    case searchResult = "搜索与资料库结果", location = "位置入口", resourceLibrary = "资料库入口"
    case stack = "暂存区项目", tab = "标签页", breadcrumb = "路径分段", column = "列头"
    case remoteFile = "远程文件", remoteFolder = "远程目录"
    var id: Self { self }

    var catalog: [String] {
        switch self {
        case .file: ["open", "preview", "copyName", "path", "collect", "rename", "extract", "copy", "cut", "copyAcross", "moveAcross", "share", "trash",
                     "openWith", "defaultOpenWith", "compress", "info", "finderInfo", "reveal", "inspector", "favorite"]
        case .directory: ["open", "newTab", "otherPane", "copyName", "path", "collect", "rename", "copy", "cut", "copyAcross", "moveAcross", "share", "trash",
                          "paste", "compress", "info", "finderInfo", "reveal", "terminal", "systemTerminal", "pin"]
        case .selection: ["open", "preview", "copyName", "path", "collect", "rename", "copy", "cut", "copyAcross", "moveAcross", "share", "trash", "compress", "finderInfo"]
        case .background: ["folder", "paste", "refresh", "text", "terminal", "hidden", "sort.name", "sort.type", "sort.size",
                           "sort.modified", "sort.location", "group.none", "group.type"]
        case .searchResult: ["open", "locate", "copyName", "path", "collect", "rename", "extract", "copy", "cut", "copyAcross", "moveAcross", "share", "trash",
                             "paste", "openWith", "defaultOpenWith", "compress", "info", "finderInfo", "reveal", "newTab", "otherPane",
                             "terminal", "systemTerminal", "pin", "inspector", "favorite", "preview"]
        case .location: ["open", "newTab", "otherPane", "rename", "terminal", "pin", "paste", "path", "compress", "info", "finderInfo", "systemTerminal", "up",
                         "down", "unpin", "eject", "reconnect", "refresh", "removeOffline", "connect", "disconnect", "editMapping",
                         "disableMapping", "mount", "openMount", "mountPath", "mountTerminal", "legacySCP"]
        case .resourceLibrary: ["editLibrary", "removeLibrary"]
        case .stack: ["locate", "copyTo", "moveTo", "relocate", "removeStack"]
        case .tab: ["copyName", "path", "rename", "duplicateTab", "closeOthers", "closeTab"]
        case .breadcrumb: ["path", "newTab", "terminal"]
        case .column: ["sort.name", "sort.type", "sort.size", "sort.modified", "sort.location", "group.none", "group.type"]
            + DetailColumn.optionalColumns.map { "column." + $0.rawValue } + ["defaultColumns", "resetColumns"]
        case .remoteFile: ["download", "scpAddress", "sftpAddress", "info", "path", "mountPath", "preview", "rename", "trash"]
        case .remoteFolder: ["open", "download", "scpAddress", "sftpAddress", "info", "terminal", "path", "mountPath", "upload", "rename", "trash"]
        }
    }

    var optionalTools: [String] {
        switch self {
        case .file, .searchResult, .selection: ["gitStatus", "externalDiff", "checksum"]
        case .directory, .background: ["gitStatus", "externalDiff"]
        default: []
        }
    }

    var editableKeys: [String] { catalog + optionalTools }

    var primaryCount: Int {
        switch self {
        case .file, .directory, .selection: 6
        case .location: 5
        case .background: 3
        case .searchResult: 5
        case .column: 7
        case .remoteFile: 4
        case .remoteFolder: 6
        default: catalog.count
        }
    }

    var defaults: [MenuPlacement] {
        catalog.enumerated().map { index, key in
            let section = fixedSection(for: key) ?? (index < primaryCount || key == "trash" ? .primary : .more)
            return MenuPlacement(id: key, section: section)
        }
    }

    func fixedSection(for key: String) -> MenuSection? {
        if key == "pin" { return .more }
        if key == "terminal" && self != .remoteFolder { return .more }
        if key == "copyName" && [.file, .directory, .selection, .searchResult].contains(self) { return .primary }
        if (self == .directory || self == .searchResult) && (key == "path" || key == "collect") { return .primary }
        if key == "rename" && (self == .directory || self == .searchResult || self == .location) { return .primary }
        return primaryFileActionIcon(key) == nil ? nil : .primary
    }

    func primaryFileActionIcon(_ key: String?) -> String? {
        switch self {
        case .file, .directory, .selection, .searchResult:
            switch key {
            case "copy", "copyAcross": return "doc.on.doc"
            case "cut": return "scissors"
            case "moveAcross": return "arrow.right"
            case "share": return "square.and.arrow.up"
            case "extract": return "folder.badge.plus"
            default: return nil
            }
        default: return nil
        }
    }
}

enum ContextCommandGroup: Equatable {
    case open, organize, transfer, location, delete

    init(key: String?) {
        switch key {
        case "open", "openWith", "defaultOpenWith", "preview", "newTab", "otherPane", "terminal", "systemTerminal":
            self = .open
        case "copy", "cut", "paste", "copyAcross", "moveAcross", "copyTo", "moveTo", "share":
            self = .transfer
        case "copyName", "path", "locate", "reveal", "info", "finderInfo", "inspector", "pin", "unpin", "eject", "reconnect":
            self = .location
        case "trash", "removeStack", "removeLibrary", "removeOffline":
            self = .delete
        default:
            self = .organize
        }
    }
}

@MainActor
func contextCommandGroups(_ commands: [FileCommand]) -> [[FileCommand]] {
    var groups: [[FileCommand]] = []
    var previous: ContextCommandGroup?
    for command in commands {
        let group = ContextCommandGroup(key: command.key)
        if group != previous {
            groups.append([command])
            previous = group
        } else {
            groups[groups.count - 1].append(command)
        }
    }
    return groups
}

enum MenuSection: String, Codable, CaseIterable, Identifiable {
    case primary = "首层", more = "更多", hidden = "隐藏"
    var id: Self { self }
}

struct MenuPlacement: Codable, Identifiable, Equatable {
    let id: String
    var section: MenuSection
}

struct MenuSections<Item> {
    var primary: [Item]
    var more: [Item] = []
    var last: [Item] = []
    var optional: [Item] = []
    var makeOptional: (([String]) -> [Item])?
    var all: [Item] { primary + more + last }

    func map<Output>(_ transform: (Item) -> Output) -> MenuSections<Output> {
        .init(primary: primary.map(transform), more: more.map(transform), last: last.map(transform), optional: optional.map(transform))
    }

    func arranged(for object: MenuObject, configuration: [MenuPlacement]?,
                  key: (Item) -> String?, destructive: (Item) -> Bool) -> Self {
        var seen = Set<String>()
        func unseen(_ item: Item) -> Bool { key(item).map { seen.insert($0).inserted } ?? true }
        guard let configuration, !configuration.isEmpty else {
            return Self(primary: primary.filter(unseen), more: more.filter(unseen), last: last.filter(unseen))
        }
        let enabled = configuration.compactMap { $0.section != .hidden && object.optionalTools.contains($0.id) ? $0.id : nil }
        let extra = enabled.isEmpty ? [] : makeOptional?(enabled) ?? optional
        let commands = Dictionary((all + extra).compactMap { item in key(item).map { ($0, item) } },
                                  uniquingKeysWith: { first, _ in first })
        var result = Self(primary: [])
        for placement in configuration {
            guard let command = commands[placement.id], unseen(command) else { continue }
            switch object.fixedSection(for: placement.id) ?? placement.section {
            case .primary:
                if destructive(command) || placement.id == "trash" || last.contains(where: { key($0) == placement.id }) { result.last.append(command) }
                else { result.primary.append(command) }
            case .more: result.more.append(command)
            case .hidden: break
            }
        }
        result.primary += primary.filter(unseen)
        result.more += more.filter(unseen)
        result.last += last.filter(unseen)
        return result
    }
}

typealias MenuParts = MenuSections<FileCommand>

extension Library {
    func effectiveMenu(_ object: MenuObject, workspaceID: UUID?) -> [MenuPlacement]? {
        let workspace = namedWorkspaces.first { $0.id == workspaceID }
        let layout = workspace?.menuOverrides?[object] ?? menuLayouts[object]
        return layout?.map { placement in
            guard let section = object.fixedSection(for: placement.id) else { return placement }
            return MenuPlacement(id: placement.id, section: section)
        }
    }

    func saveMenu(_ layout: [MenuPlacement]?, for object: MenuObject, workspaceID: UUID?) {
        if let workspaceID {
            guard let index = namedWorkspaces.firstIndex(where: { $0.id == workspaceID }) else { return }
            var overrides = namedWorkspaces[index].menuOverrides ?? [:]
            overrides[object] = layout
            namedWorkspaces[index].menuOverrides = overrides.isEmpty ? nil : overrides
        } else {
            menuLayouts[object] = layout
        }
    }
}

extension Browser {
    func menuParts(_ object: MenuObject, defaults: MenuParts) -> MenuParts {
        defaults.arranged(for: object, configuration: library.effectiveMenu(object, workspaceID: workspaceID),
                          key: { $0.key }, destructive: { $0.destructive })
    }

    func customizeMenu(_ object: MenuObject, defaults: MenuParts = .init(primary: [])) {
        var preview = defaults.map(MenuPreviewItem.init)
        preview.optional = defaults.makeOptional?(object.optionalTools).map(MenuPreviewItem.init) ?? []
        menuEditor = MenuEditorRequest(object: object, previewParts: defaults.all.isEmpty ? nil : preview)
    }

    func configuredMenu(_ object: MenuObject, defaults: MenuParts) -> NSMenu {
        let parts = menuParts(object, defaults: defaults)
        return commandMenu(parts.primary, more: parts.more + [customizeMenuCommand(object, defaults: defaults)],
                           last: parts.last, grouped: true)
    }

    func customizeMenuCommand(_ object: MenuObject, defaults: MenuParts) -> FileCommand {
        FileCommand(title: "自定义此菜单…", icon: "slider.horizontal.3") {
            DispatchQueue.main.async { self.customizeMenu(object, defaults: defaults) }
        }
    }
}

struct ConfiguredMenuActions: View {
    let browser: Browser
    let object: MenuObject
    let defaults: MenuParts

    var body: some View {
        let parts = browser.menuParts(object, defaults: defaults)
        group(parts.primary)
        if !parts.last.isEmpty {
            if !parts.primary.isEmpty { Divider() }
            group(parts.last)
        }
        if !parts.primary.isEmpty || !parts.last.isEmpty { Divider() }
        Menu {
            group(parts.more + [browser.customizeMenuCommand(object, defaults: defaults)])
        } label: {
            Label("更多", systemImage: "ellipsis.circle").labelStyle(.titleAndIcon)
        }
    }

    private func group(_ commands: [FileCommand]) -> some View {
        ForEach(Array(contextCommandGroups(commands).enumerated()), id: \.offset) { index, commands in
            if index > 0 { Divider() }
            ForEach(Array(commands.enumerated()), id: \.offset) { _, command in
                Button(action: command.perform) {
                    Label { Text(command.menuTitle) } icon: { Image(nsImage: command.menuImage) }
                        .labelStyle(.titleAndIcon)
                }
                .disabled(!command.enabled)
            }
        }
    }
}
