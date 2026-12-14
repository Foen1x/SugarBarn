import Darwin
import FileCore
import Foundation
import Observation

struct FileIconThemeOrigin: Codable, Equatable {
    let download: URL

    var latest: URL? {
        guard let parts = Self.releaseParts(download) else { return nil }
        return URL(string: "https://github.com/\(parts[0])/\(parts[1])/releases/latest/download/\(parts[5])")
    }

    func matches(_ other: Self) -> Bool {
        guard let left = Self.releaseParts(download), let right = Self.releaseParts(other.download) else { return false }
        return left[0].lowercased() == right[0].lowercased() && left[1].lowercased() == right[1].lowercased() && left[5] == right[5]
    }

    static func releaseURL(_ text: String) throws -> URL {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), releaseParts(url) != nil else {
            throw FileProblem("请输入以 .macosplorer-theme.zip 结尾的 GitHub Release 下载链接。")
        }
        return url
    }

    private static func releaseParts(_ url: URL) -> [String]? {
        guard url.scheme == "https", url.host?.lowercased() == "github.com",
              url.port == nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        let items = Array(url.pathComponents.dropFirst())
        guard items.count == 6, items[2] == "releases",
              (items[3] == "latest" && items[4] == "download") || items[3] == "download",
              items[5].hasSuffix(".macosplorer-theme.zip"),
              items.allSatisfy({ $0 != "." && $0 != ".." && !$0.isEmpty && !$0.contains("/") && !$0.contains("\\") }) else { return nil }
        // Reconstructing the latest URL keeps the original GitHub owner, repository and attachment name.
        guard [items[0], items[1], items[5]].allSatisfy({
            $0.range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil
        }) else { return nil }
        return items
    }
}

enum FileIconThemeDownloads {
    static let catalogURL = URL(string: "https://github.com/Foen1x/macosplorer/releases/download/file-icon-themes/catalog.json")!

    static func officialAssetURL(_ id: FileIconTheme) -> URL {
        catalogURL.deletingLastPathComponent().appendingPathComponent("\(id.rawValue).macosplorer-theme.zip")
    }

    static func bundledCatalog() -> [FileIconThemeCatalog.Entry] {
        guard let url = FileIconThemeStore.bundledRoot?.appendingPathComponent("download-catalog.json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? decodeCatalog(data)) ?? []
    }

    static func catalog() async throws -> [FileIconThemeCatalog.Entry] {
        let data = try await fetch(catalogURL, maximum: 512 * 1024, timeout: 15)
        return try decodeCatalog(data)
    }

    private static func decodeCatalog(_ data: Data) throws -> [FileIconThemeCatalog.Entry] {
        let result = try JSONDecoder().decode(FileIconThemeCatalog.self, from: data)
        guard result.formatVersion == 1 else { throw FileProblem("主题目录需要其他版本的 SugarBarn。") }
        var ids = Set<FileIconTheme>()
        for entry in result.themes {
            try entry.manifest.validate()
            _ = try FileIconThemeOrigin.releaseURL(entry.download.absoluteString)
            guard ids.insert(entry.id).inserted,
                  entry.sha256.range(of: #"^[0-9a-fA-F]{64}$"#, options: .regularExpression) != nil else {
                throw FileProblem("主题目录包含重复主题或无效校验值。")
            }
        }
        return result.themes
    }

    static func prepare(from url: URL, entry: FileIconThemeCatalog.Entry? = nil) async throws -> FileIconThemePackage {
        let data = try await fetch(url, maximum: FileIconThemePackage.maximumDownloadSize)
        let worker = Task.detached(priority: .userInitiated) {
            try FileIconThemePackage(data, origin: url, catalog: entry)
        }
        return try await worker.value
    }

    private static func fetch(_ url: URL, maximum: Int, timeout: TimeInterval = 30) async throws -> Data {
        do {
            return try await fetchOnce(url, maximum: maximum, timeout: timeout)
        } catch let error as URLError where error.code == .secureConnectionFailed || error.code == .networkConnectionLost {
            try Task.checkCancellation()
            do {
                return try await fetchOnce(url, maximum: maximum, timeout: timeout)
            } catch let failure as URLError where failure.code == .secureConnectionFailed {
                let host = failure.failingURL?.host ?? url.host ?? "GitHub"
                throw FileProblem("与 \(host) 的 TLS 握手失败。请检查代理是否可以访问此域名，再刷新目录或重试下载。")
            }
        }
    }

    private static func fetchOnce(_ url: URL, maximum: Int, timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let session = try AppNetworkProxy.session()
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let final = http.url, final.scheme == "https", let host = final.host?.lowercased(),
              host == "github.com" || host.hasSuffix(".githubusercontent.com") else {
            throw FileProblem("无法从 GitHub 下载主题。\((response as? HTTPURLResponse).map { "（HTTP \($0.statusCode)）" } ?? "")")
        }
        guard response.expectedContentLength <= maximum else { throw FileProblem("下载大小超出限制。") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximum else { throw FileProblem("下载大小超出限制。") }
            data.append(byte)
        }
        return data
    }
}

@MainActor
@Observable
final class FileIconThemeStore {
    struct Theme: Identifiable {
        let manifest: FileIconThemeManifest
        let directory: URL
        let origin: FileIconThemeOrigin?
        var id: FileIconTheme { manifest.id }
    }

    static let shared = FileIconThemeStore()
    nonisolated static let bundledRoot = Bundle.appResources.resourceURL?.appendingPathComponent("FileIconThemes", isDirectory: true)
    private let bundled: [Theme]
    private let root: URL
    private(set) var installed: [FileIconTheme: Theme] = [:]
    private(set) var revision = 0

    init(root: URL = SugarBarnStorage.url(for: "FileIconThemes", directoryHint: .isDirectory),
         bundledRoot: URL? = FileIconThemeStore.bundledRoot) {
        self.root = root
        let decoder = JSONDecoder()
        if let bundledRoot,
           let data = try? Data(contentsOf: bundledRoot.appendingPathComponent("catalog.json")),
           let ids = try? decoder.decode([FileIconTheme].self, from: data) {
            self.bundled = ids.compactMap { Self.theme(at: bundledRoot.appendingPathComponent($0.rawValue), installed: false) }
        } else {
            self.bundled = []
        }
        let directories = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                                        options: .skipsHiddenFiles)) ?? []
        for directory in directories {
            if let theme = Self.theme(at: directory, installed: true) { installed[theme.id] = theme }
        }
    }

    var options: [FileIconTheme] {
        let builtIn = bundled.map(\.id)
        let extra = installed.values.filter { !builtIn.contains($0.id) }.sorted {
            let order = $0.manifest.title.localizedStandardCompare($1.manifest.title)
            return order == .orderedSame ? $0.id.rawValue < $1.id.rawValue : order == .orderedAscending
        }
        return [.system, .vscodeIcons] + builtIn.filter { $0 != .vscodeIcons } + extra.map(\.id)
    }

    func theme(_ id: FileIconTheme) -> Theme? { installed[id] ?? bundled.first { $0.id == id } }

    func selection(_ id: FileIconTheme) -> FileIconTheme {
        id == .system || theme(id) != nil ? id : .vscodeIcons
    }

    func install(_ package: FileIconThemePackage) throws {
        let id = package.manifest.id
        let origin = FileIconThemeOrigin(download: package.origin)
        let previous = theme(id)
        if let oldOrigin = previous?.origin {
            guard origin.matches(oldOrigin) else { throw FileProblem("同名主题已从另一个来源安装。") }
        } else if previous != nil, !origin.matches(FileIconThemeOrigin(download: FileIconThemeDownloads.officialAssetURL(id))) {
            throw FileProblem("此主题标识已由内置主题使用。")
        }
        try installValidated(package, origin: origin, previous: previous)
    }

    func remove(_ id: FileIconTheme) throws {
        guard let theme = installed[id] else { return }
        let trash = root.appendingPathComponent(".removed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.moveItem(at: theme.directory, to: trash)
        installed.removeValue(forKey: id)
        try? FileManager.default.removeItem(at: trash)
        revision += 1
        IconCache.invalidate()
    }

    private func installValidated(_ package: FileIconThemePackage, origin: FileIconThemeOrigin, previous: Theme?) throws {
        guard previous.map({ package.manifest.newer(than: $0.manifest) }) ?? true else {
            throw FileProblem("已安装此版本或更高版本。")
        }
        let fm = FileManager.default
        let id = package.manifest.id
        let destination = root.appendingPathComponent(id.rawValue, isDirectory: true)
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging.appendingPathComponent("icons"), withIntermediateDirectories: false)
        for (path, data) in package.files {
            try data.write(to: staging.appendingPathComponent(path))
        }
        try JSONEncoder().encode(origin).write(to: staging.appendingPathComponent(FileIconThemePackage.sourceName))
        if installed[id] != nil {
            guard renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
        installed[id] = Theme(manifest: package.manifest, directory: destination, origin: origin)
        revision += 1
        IconCache.invalidate()
    }

    private static func theme(at directory: URL, installed: Bool) -> Theme? {
        let decoder = JSONDecoder()
        guard let properties = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              properties.isDirectory == true, properties.isSymbolicLink != true,
              let data = try? Data(contentsOf: directory.appendingPathComponent(FileIconThemePackage.manifestName)),
              let manifest = try? decoder.decode(FileIconThemeManifest.self, from: data),
              manifest.id.rawValue == directory.lastPathComponent, (try? manifest.validate()) != nil else { return nil }
        if !installed { return Theme(manifest: manifest, directory: directory, origin: nil) }
        guard let source = try? Data(contentsOf: directory.appendingPathComponent(FileIconThemePackage.sourceName)),
              let origin = try? decoder.decode(FileIconThemeOrigin.self, from: source),
              (try? FileIconThemeOrigin.releaseURL(origin.download.absoluteString)) != nil else { return nil }
        return Theme(manifest: manifest, directory: directory, origin: origin)
    }
}
