import AppKit
import CryptoKit
import FileCore
import ImageIO
import UniformTypeIdentifiers

struct FileIconThemeManifest: Codable {
    let formatVersion: Int
    let id: FileIconTheme
    let title: String
    let author: String
    let version: String
    let source: URL

    func validate() throws {
        guard formatVersion == 1 else { throw FileProblem("此主题包格式需要其他版本的 Macosplorer。") }
        guard FileIconThemePackage.validID(id.rawValue), id != .system,
              (1...100).contains(title.count), (1...100).contains(author.count),
              version.range(of: #"^[0-9]{1,6}(\.[0-9]{1,6}){0,3}$"#, options: .regularExpression) != nil,
              source.scheme == "https", source.host != nil else {
            throw FileProblem("主题包的名称、版本或来源无效。")
        }
    }

    func newer(than other: Self) -> Bool { version.compare(other.version, options: .numeric) == .orderedDescending }
}

struct FileIconThemeCatalog: Decodable {
    struct Entry: Decodable, Identifiable {
        let manifest: FileIconThemeManifest
        let download: URL
        let sha256: String
        var id: FileIconTheme { manifest.id }
    }

    let formatVersion: Int
    let themes: [Entry]
}

struct FileIconThemePackage {
    static let maximumDownloadSize = 20 * 1024 * 1024
    static let manifestName = "manifest.json"
    static let sourceName = "installation.json"
    private static let licenseName = "LICENSE.txt"

    let manifest: FileIconThemeManifest
    let origin: URL
    let files: [String: Data]
    let dark: FileIconAssociations
    let light: FileIconAssociations

    init(_ data: Data, origin: URL, catalog: FileIconThemeCatalog.Entry? = nil) throws {
        guard data.count <= Self.maximumDownloadSize else { throw FileProblem("主题包下载大小超出限制。") }
        if let catalog {
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard catalog.sha256.lowercased() == hash else { throw FileProblem("主题包的 SHA-256 校验失败。") }
        }
        files = try FileArchive.readZIP(data, maximumBytes: 32 * 1024 * 1024, maximumEntries: 6_000)
        let decoder = JSONDecoder()
        guard let metadata = files[Self.manifestName],
              let darkData = files["dark.json"], let lightData = files["light.json"],
              let license = files[Self.licenseName], !license.isEmpty else {
            throw FileProblem("主题包缺少清单、图标映射或许可说明。")
        }
        manifest = try decoder.decode(FileIconThemeManifest.self, from: metadata)
        try manifest.validate()
        if let catalog {
            guard manifest.id == catalog.id, manifest.version == catalog.manifest.version else {
                throw FileProblem("下载的主题包与目录中的标识或版本不符。")
            }
        }
        self.origin = origin
        dark = try decoder.decode(FileIconAssociations.self, from: darkData)
        light = try decoder.decode(FileIconAssociations.self, from: lightData)
        for (path, contents) in files {
            switch path {
            case Self.manifestName, Self.licenseName, "light.json", "dark.json": continue
            default:
                guard path.hasPrefix("icons/"), Self.validAsset(String(path.dropFirst(6))),
                      Self.validPNG(contents) else { throw FileProblem("主题包包含无效图标或未知文件。") }
            }
        }
        guard dark.assets.union(light.assets).allSatisfy({ Self.validAsset($0) && files["icons/\($0)"] != nil }) else {
            throw FileProblem("主题包的图标映射引用了缺失或无效的图标。")
        }
    }

    func artwork(for path: String, directory: Bool, lightMode: Bool) -> NSImage? {
        let mapping = lightMode ? light : dark
        let type = UTType(filenameExtension: (path as NSString).pathExtension)
        guard let asset = mapping.asset(path: path, directory: directory, contentType: type),
              let data = files["icons/\(asset)"] else { return nil }
        return NSImage(data: data)
    }

    static func validID(_ id: String) -> Bool {
        id.range(of: #"^[a-z0-9][a-z0-9._-]{0,79}$"#, options: .regularExpression) != nil
    }

    static func validAsset(_ name: String) -> Bool {
        name.count <= 200 && name.hasSuffix(".png") && name != ".png" &&
            !name.contains("/") && !name.contains("\\") && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func validPNG(_ data: Data) -> Bool {
        guard let image = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(image) as String? == UTType.png.identifier,
              CGImageSourceGetCount(image) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return false }
        return (1...256).contains(width) && (1...256).contains(height) &&
            CGImageSourceCreateImageAtIndex(image, 0, nil) != nil && CGImageSourceGetStatusAtIndex(image, 0) == .statusComplete
    }
}
