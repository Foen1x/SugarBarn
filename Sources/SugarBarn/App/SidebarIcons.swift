import AppKit
import UniformTypeIdentifiers

struct SidebarIconItem: Identifiable {
    let id: String
    let name: String
    let symbol: String
    var folder: URL? = nil
    var personalized = true

    static func quickAccessID(_ id: String) -> String { "quickAccess." + id }
    static func finderFavoriteID(_ id: String) -> String { "finderFavorite." + id }
}

extension QuickAccessItem {
    var sidebarIconItem: SidebarIconItem {
        SidebarIconItem(id: SidebarIconItem.quickAccessID(id), name: name, symbol: icon,
                        folder: pin?.availableURL ?? url, personalized: pin == nil)
    }
}

extension SmartFolder {
    var sidebarIconItem: SidebarIconItem {
        SidebarIconItem(id: "smartFolder." + id.uuidString, name: name, symbol: "folder.badge.gearshape")
    }
}

extension FinderFavorite {
    var sidebarIconItem: SidebarIconItem {
        SidebarIconItem(id: SidebarIconItem.finderFavoriteID(id), name: name, symbol: "folder", folder: url)
    }
}

extension ResourceLibrary {
    var sidebarIconItem: SidebarIconItem {
        SidebarIconItem(id: "resourceLibrary." + id.uuidString, name: name, symbol: "books.vertical")
    }
}

extension RemoteMapping {
    var sidebarIconItem: SidebarIconItem {
        SidebarIconItem(id: "remoteMapping." + id.uuidString, name: name, symbol: "network")
    }
}

extension Preferences {
    func sidebarIcon(for id: String, theme: FileIconTheme) -> String? {
        sidebarItemIcons?[id]?[theme.rawValue]
    }

    mutating func setSidebarIcon(_ icon: String?, for id: String, theme: FileIconTheme) {
        var itemIcons = sidebarItemIcons?[id] ?? [:]
        itemIcons[theme.rawValue] = icon
        sidebarItemIcons = sidebarItemIcons ?? [:]
        sidebarItemIcons?[id] = itemIcons.isEmpty ? nil : itemIcons
        if sidebarItemIcons?.isEmpty == true { sidebarItemIcons = nil }
    }

    @MainActor
    func sidebarIconImage(for id: String, theme: FileIconTheme, light: Bool) -> NSImage? {
        guard let icon = sidebarIcon(for: id, theme: theme) else { return nil }
        return SidebarThemeIcon.image(for: icon, theme: theme, light: light)
    }
}

@MainActor
struct SidebarThemeIcon: Identifiable {
    let id: String
    let title: String

    private static let systemTypes: [(type: UTType, title: String)] = [
        (.folder, "文件夹"), (.data, "文件"), (.applicationBundle, "应用程序"),
        (.pdf, "PDF"), (.plainText, "文本"), (.rtf, "富文本"),
        (.png, "图片"), (.mp3, "音频"), (.mpeg4Movie, "视频"),
        (.zip, "压缩包"), (.url, "链接")
    ]

    static func choices(for theme: FileIconTheme) -> [Self] {
        if theme == .system {
            return systemTypes.map { Self(id: $0.type.identifier, title: $0.title) }
        }

        let dark = IconCache.associations(for: theme, light: false)
        let light = IconCache.associations(for: theme, light: true)
        var seen = Set<[String]>()
        var choices: [Self] = []
        // The association name identifies the same icon in both appearances.
        let groups: [(String, [String: String], [String: String])] = [
            ("folder:", dark?.folderNames ?? [:], light?.folderNames ?? [:]),
            ("name:", dark?.fileNames ?? [:], light?.fileNames ?? [:]),
            ("extension:", dark?.fileExtensions ?? [:], light?.fileExtensions ?? [:])
        ]
        for (id, title) in [("folder", "文件夹"), ("file", "文件")] {
            if let assets = assetPair(for: id, dark: dark, light: light), seen.insert(assets).inserted {
                choices.append(Self(id: id, title: title))
            }
        }
        for (prefix, darkNames, lightNames) in groups {
            let names = Set(darkNames.keys).union(lightNames.keys).sorted()
            var group: [Self] = []
            for name in names {
                let darkAsset = darkNames[name] ?? lightNames[name]
                let lightAsset = lightNames[name] ?? darkNames[name]
                guard let darkAsset, let lightAsset, seen.insert([darkAsset, lightAsset]).inserted else { continue }
                let title = (darkAsset as NSString).deletingPathExtension
                group.append(Self(id: prefix + name, title: title))
            }
            choices.append(contentsOf: group.sorted {
                let order = $0.title.localizedStandardCompare($1.title)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            })
        }
        return choices
    }

    static func image(for id: String, theme: FileIconTheme, light: Bool) -> NSImage? {
        if theme == .system {
            guard let type = systemTypes.first(where: { $0.type.identifier == id })?.type else { return nil }
            return IconCache.systemIcon(for: type)
        }
        guard let asset = IconCache.associations(for: theme, light: light).flatMap({ asset(for: id, in: $0) })
            ?? IconCache.associations(for: theme, light: !light).flatMap({ asset(for: id, in: $0) }) else { return nil }
        return IconCache.themeImage(asset, theme: theme)
    }

    private static func assetPair(for id: String, dark: FileIconAssociations?, light: FileIconAssociations?) -> [String]? {
        let darkAsset = dark.flatMap { asset(for: id, in: $0) }
        let lightAsset = light.flatMap { asset(for: id, in: $0) }
        guard let first = darkAsset ?? lightAsset, let second = lightAsset ?? darkAsset else { return nil }
        return [first, second]
    }

    private static func asset(for id: String, in associations: FileIconAssociations) -> String? {
        if id == "folder" { return associations.folder }
        if id == "file" { return associations.file }
        let parts = id.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let key = String(parts[1])
        switch parts[0] {
        case "folder": return associations.folderNames[key]
        case "name": return associations.fileNames[key]
        case "extension": return associations.fileExtensions[key]
        default: return nil
        }
    }
}

extension Library {
    func sidebarIconItems(in section: SidebarSection) -> [SidebarIconItem] {
        switch section {
        case .quickAccess: quickAccessItems.map(\.sidebarIconItem)
        case .finderFavorites: FinderFavorites.shared.items.map(\.sidebarIconItem)
        case .smartFolders: smartFolders.map(\.sidebarIconItem)
        case .libraries: resourceLibraries.map(\.sidebarIconItem)
        case .remote: remoteMappings.map(\.sidebarIconItem)
        default: []
        }
    }
}
