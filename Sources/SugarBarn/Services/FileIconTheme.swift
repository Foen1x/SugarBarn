import AppKit
import FileCore
import UniformTypeIdentifiers

struct FileIconTheme: RawRepresentable, Hashable, Codable, Identifiable {
    let rawValue: String
    var id: Self { self }

    static let system = Self(rawValue: "system")
    static let material = Self(rawValue: "material")
    static let vscodeIcons = Self(rawValue: "vscode-icons")
    static let catppuccin = Self(rawValue: "catppuccin")

    init(rawValue: String) { self.rawValue = rawValue }
    init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct FileIconAssociations: Decodable {
    let file: String
    let folder: String
    let fileNames: [String: String]
    let fileExtensions: [String: String]
    let folderNames: [String: String]

    var assets: Set<String> {
        Set([file, folder]).union(fileNames.values).union(fileExtensions.values).union(folderNames.values)
    }

    func asset(path: String, directory: Bool, contentType: UTType?) -> String? {
        let components = path.lowercased().split(separator: "/")
        let names = directory ? folderNames : fileNames
        let leaf = components.last ?? ""
        if let name = qualifiedAsset(components, in: names) ?? names[String(leaf)] { return name }
        if directory { return folder }

        let dots = leaf.indices.dropFirst().filter { leaf[$0] == "." }
        let parent = components.dropLast().last
        for dot in dots {
            let ext = String(leaf[leaf.index(after: dot)...])
            if let parent, let image = fileExtensions["\(parent)/\(ext)"] { return image }
            if let image = fileExtensions[ext] { return image }
        }
        if let contentType {
            if let ext = contentType.preferredFilenameExtension, let image = fileExtensions[ext] { return image }
            if let family = Self.typeFamilies.first(where: { contentType.conforms(to: $0.type) }),
               let image = fileExtensions[family.suffix] { return image }
            if !contentType.isDynamic && contentType != .data && contentType != .item { return nil }
        }
        return file
    }

    func namedFolderAsset(path: String, aliases: [String]) -> String? {
        let components = path.lowercased().split(separator: "/")
        return aliases.lazy.compactMap { folderNames[$0] }.first
            ?? qualifiedAsset(components, in: folderNames)
            ?? components.last.flatMap { folderNames[String($0)] }
    }

    private func qualifiedAsset(_ components: [Substring], in names: [String: String]) -> String? {
        guard components.count > 1 else { return nil }
        // Test qualified names from longest to shortest without joining the
        // same components again for every ancestor of every visible file.
        var suffix = components.joined(separator: "/")[...]
        while let slash = suffix.firstIndex(of: "/") {
            if let icon = names[String(suffix)] { return icon }
            suffix = suffix[suffix.index(after: slash)...]
        }
        return nil
    }

    private static let typeFamilies: [(type: UTType, suffix: String)] = [
        (.image, "png"), (.audio, "mp3"), (.movie, "mp4"),
        (.archive, "zip"), (.plainText, "txt")
    ]
}

@MainActor
enum IconCache {
    private struct Variant: Hashable {
        let theme: FileIconTheme
        let light: Bool
    }

    private static var themes: [Variant: FileIconAssociations] = [:]
    private static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 1_024
        cache.totalCostLimit = 24 * 1_024 * 1_024
        return cache
    }()

    static func icon(for entry: FileEntry, theme: FileIconTheme = .system, light: Bool = false) -> NSImage {
        if entry.isPackage || entry.isAlias || entry.isLink {
            return cached("path:" + entry.id) { NSWorkspace.shared.icon(forFile: entry.url.path) }
        }
        return icon(path: entry.id, directory: entry.browsable, contentType: entry.contentType, theme: theme, light: light)
    }

    static func icon(path: String, directory: Bool, contentType: UTType? = nil,
                     theme: FileIconTheme, light: Bool) -> NSImage {
        let type = contentType ?? UTType(filenameExtension: (path as NSString).pathExtension)
        if theme != .system, let definition = associations(for: theme, light: light),
           let asset = definition.asset(path: path, directory: directory, contentType: type),
           let image = themeImage(asset, theme: theme) {
            return image
        }
        let systemType = directory ? UTType.folder : type ?? .data
        return systemIcon(for: systemType)
    }

    static func navigationFolder(path: String, aliases: [String], theme: FileIconTheme, light: Bool) -> NSImage? {
        if theme == .system {
            return cached("path:" + path) { NSWorkspace.shared.icon(forFile: path) }
        }
        guard let asset = associations(for: theme, light: light)?.namedFolderAsset(path: path, aliases: aliases) else { return nil }
        return themeImage(asset, theme: theme)
    }

    static func genericFolder(theme: FileIconTheme, light: Bool) -> NSImage {
        if let asset = associations(for: theme, light: light)?.folder,
           let image = themeImage(asset, theme: theme) { return image }
        return systemIcon(for: .folder)
    }

    static func associations(for theme: FileIconTheme, light: Bool) -> FileIconAssociations? {
        let variant = Variant(theme: theme, light: light)
        if let associations = themes[variant] { return associations }
        guard let root = themeDirectory(theme),
              let data = try? Data(contentsOf: root.appendingPathComponent(light ? "light.json" : "dark.json")),
              let associations = try? JSONDecoder().decode(FileIconAssociations.self, from: data) else { return nil }
        themes[variant] = associations
        return associations
    }

    static func themeDirectory(_ theme: FileIconTheme) -> URL? {
        FileIconThemeStore.shared.theme(theme)?.directory
    }

    static func invalidate(path: String) {
        images.removeObject(forKey: ("path:" + path) as NSString)
    }

    static func invalidate() {
        themes.removeAll()
        images.removeAllObjects()
    }

    static func systemIcon(for type: UTType) -> NSImage {
        cached("type:" + type.identifier) { NSWorkspace.shared.icon(for: type) }
    }

    static func themeImage(_ asset: String, theme: FileIconTheme) -> NSImage? {
        guard FileIconThemePackage.validAsset(asset) else { return nil }
        let key = "\(theme.rawValue):\(asset)" as NSString
        if let image = images.object(forKey: key) { return image }
        guard let url = themeDirectory(theme)?.appendingPathComponent("icons", isDirectory: true).appendingPathComponent(asset),
              let image = NSImage(contentsOf: url), image.isValid else { return nil }
        store(image, forKey: key)
        return image
    }

    private static func cached(_ key: String, load: () -> NSImage) -> NSImage {
        if let image = images.object(forKey: key as NSString) { return image }
        let image = load()
        store(image, forKey: key as NSString)
        return image
    }

    private static func store(_ image: NSImage, forKey key: NSString) {
        let cost = image.representations.reduce(0) { total, representation in
            let rowBytes = (representation as? NSBitmapImageRep)?.bytesPerRow ?? max(64, representation.pixelsWide) * 4
            return total + rowBytes * max(1, representation.pixelsHigh)
        }
        images.setObject(image, forKey: key, cost: max(64 * 64 * 4, cost))
    }
}
