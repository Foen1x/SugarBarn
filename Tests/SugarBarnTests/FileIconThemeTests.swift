import AppKit
import FileCore
import UniformTypeIdentifiers
import XCTest
@testable import SugarBarn

final class FileIconThemeTests: XCTestCase {
    func testFileAndFolderIconMatching() {
        let associations = FileIconAssociations(
            file: "file.svg", folder: "folder.svg",
            fileNames: ["dockerfile": "docker.svg", ".github/workflows/build.yml": "actions.svg"],
            fileExtensions: ["gz": "gzip.svg", "tar.gz": "tar.svg", "png": "image.svg"],
            folderNames: ["src": "source.svg", "home": "home.svg", "downloads": "download.svg"]
        )
        XCTAssertEqual(associations.asset(path: "/repo/Dockerfile", directory: false, contentType: nil), "docker.svg")
        XCTAssertEqual(associations.asset(path: "/repo/.github/workflows/build.yml", directory: false, contentType: nil), "actions.svg")
        XCTAssertEqual(associations.asset(path: "/repo/SRC", directory: true, contentType: nil), "source.svg")
        XCTAssertEqual(associations.namedFolderAsset(path: "/Users/example", aliases: ["home", "user"]), "home.svg")
        XCTAssertEqual(associations.namedFolderAsset(path: "/Users/example/Downloads", aliases: []), "download.svg")
        XCTAssertNil(associations.namedFolderAsset(path: "/Users/example/Custom", aliases: []))
        XCTAssertEqual(associations.asset(path: "/repo/x.tar.GZ", directory: false, contentType: nil), "tar.svg")
        XCTAssertEqual(associations.asset(path: "/repo/photo.heic", directory: false, contentType: .heic), "image.svg")
        XCTAssertEqual(associations.asset(path: "/repo/unknown", directory: false, contentType: .data), "file.svg")
        XCTAssertNil(associations.asset(path: "/repo/document.pdf", directory: false, contentType: .pdf))
    }

    @MainActor
    func testBundledThemesContainArtworkReferencedByTheirAssociations() throws {
        XCTAssertEqual(Preferences().selectedFileIconTheme, .vscodeIcons)
        let store = FileIconThemeStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        XCTAssertEqual(store.options.count, 11)
        XCTAssertEqual(store.options.first, .system)
        let sampleFolder = "sugarbarn-test-" + UUID().uuidString
        for theme in store.options where theme != .system {
            let root = try XCTUnwrap(IconCache.themeDirectory(theme))
            let artwork = root.appendingPathComponent("icons", isDirectory: true)
            for light in [false, true] {
                let associations = try XCTUnwrap(IconCache.associations(for: theme, light: light))
                let missing = associations.assets.filter { !FileManager.default.fileExists(atPath: artwork.appendingPathComponent($0).path) }
                XCTAssertTrue(missing.isEmpty, "\(theme.rawValue) is missing \(missing)")
                let icon = IconCache.icon(path: sampleFolder, directory: true, theme: theme, light: light)
                XCTAssertTrue(icon.isValid)
                let name = associations.folder
                let expected = try XCTUnwrap(NSImage(contentsOf: artwork.appendingPathComponent(name)))
                XCTAssertEqual(icon.tiffRepresentation, expected.tiffRepresentation)
            }
        }
        XCTAssertNotEqual(IconCache.associations(for: .catppuccin, light: false)?.folder,
                          IconCache.associations(for: .catppuccin, light: true)?.folder)
    }

    func testPreferencesKeepTheStringRepresentationAndReadOlderSettings() throws {
        let legacy = try JSONDecoder().decode(Preferences.self, from: Data(#"{"startup":"指定目录","keys":"Mac","terminalShortcut":"⌃反引号","hidden":false,"extensions":true,"checkboxes":false}"#.utf8))
        XCTAssertNil(legacy.fileIconTheme)
        XCTAssertNil(legacy.sidebarItemIcons)
        for id in ["system", "material", "vscode-icons", "catppuccin", "contributor.extra"] {
            let data = try JSONEncoder().encode(id)
            let theme = try JSONDecoder().decode(FileIconTheme.self, from: data)
            XCTAssertEqual(theme.rawValue, id)
            XCTAssertEqual(try JSONEncoder().encode(theme), data)
        }
    }

    @MainActor
    func testSidebarArtUsesTheSavedThemeAndItsLightAndDarkVariants() throws {
        var settings = Preferences()
        let item = SidebarIconItem.quickAccessID("recentFiles")
        let folder = try XCTUnwrap(SidebarThemeIcon.choices(for: .catppuccin).first)
        XCTAssertEqual(folder.id, "folder")
        settings.setSidebarIcon(folder.id, for: item, theme: .catppuccin)
        let dark = try XCTUnwrap(settings.sidebarIconImage(for: item, theme: .catppuccin, light: false))
        let light = try XCTUnwrap(settings.sidebarIconImage(for: item, theme: .catppuccin, light: true))
        XCTAssertNotEqual(dark.tiffRepresentation, light.tiffRepresentation)
        XCTAssertNil(settings.sidebarIconImage(for: item, theme: .vscodeIcons, light: false))
        let native = try XCTUnwrap(SidebarThemeIcon.choices(for: .system).first)
        settings.setSidebarIcon(native.id, for: item, theme: .system)
        XCTAssertNotNil(settings.sidebarIconImage(for: item, theme: .system, light: false))
        settings.setSidebarIcon(nil, for: item, theme: .system)
        XCTAssertNil(settings.sidebarIcon(for: item, theme: .system))
        XCTAssertEqual(settings.sidebarIcon(for: item, theme: .catppuccin), folder.id)
        settings.setSidebarIcon("name:../../image.png", for: item, theme: .catppuccin)
        XCTAssertNil(settings.sidebarIconImage(for: item, theme: .catppuccin, light: true))
    }

    @MainActor
    func testInstallUpdateRestoreAndRemoveTheme() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let installed = scratch.appendingPathComponent("installed")
        let store = FileIconThemeStore(root: installed, bundledRoot: nil)
        let first = try makePackage(version: "1.0", scratch: scratch)
        let second = try makePackage(version: "1.1", scratch: scratch)
        let origin = try FileIconThemeOrigin.releaseURL("https://github.com/example/themes/releases/download/v1/icons.macosplorer-theme.zip")
        let changedOrigin = try FileIconThemeOrigin.releaseURL("https://github.com/example/themes/releases/download/v2/icons.macosplorer-theme.zip")
        let package = try FileIconThemePackage(first, origin: origin)
        let id = package.manifest.id
        let badHash = FileIconThemeCatalog.Entry(manifest: package.manifest, download: origin,
                                                sha256: String(repeating: "0", count: 64))
        XCTAssertThrowsError(try FileIconThemePackage(first, origin: origin, catalog: badHash))
        try store.install(package)
        XCTAssertEqual(store.selection(id), id)
        XCTAssertEqual(store.installed[id]?.manifest.version, "1.0")
        XCTAssertThrowsError(try store.install(package))
        let other = try FileIconThemeOrigin.releaseURL("https://github.com/other/themes/releases/download/v2/icons.macosplorer-theme.zip")
        XCTAssertThrowsError(try store.install(FileIconThemePackage(second, origin: other)))
        XCTAssertEqual(store.installed[id]?.manifest.version, "1.0")
        try store.install(FileIconThemePackage(second, origin: changedOrigin))
        let restarted = FileIconThemeStore(root: installed, bundledRoot: nil)
        XCTAssertEqual(restarted.installed[id]?.manifest.version, "1.1")
        XCTAssertEqual(restarted.installed[id]?.origin?.latest?.absoluteString,
                       "https://github.com/example/themes/releases/latest/download/icons.macosplorer-theme.zip")
        try restarted.remove(id)
        XCTAssertEqual(restarted.selection(id), .vscodeIcons)
        XCTAssertNil(FileIconThemeStore(root: installed, bundledRoot: nil).installed[id])
    }

    @MainActor
    private func makePackage(version: String, scratch: URL) throws -> Data {
        let pack = scratch.appendingPathComponent(version)
        let artwork = pack.appendingPathComponent("icons")
        try FileManager.default.createDirectory(at: artwork, withIntermediateDirectories: true)
        let manifest = FileIconThemeManifest(formatVersion: 1, id: FileIconTheme(rawValue: "example.icons"),
                                             title: "Example", author: "Example", version: version,
                                             source: URL(string: "https://github.com/example/themes")!)
        try JSONEncoder().encode(manifest).write(to: pack.appendingPathComponent("manifest.json"))
        let mapping = Data(#"{"file":"sample.png","folder":"sample.png","fileNames":{},"fileExtensions":{},"folderNames":{}}"#.utf8)
        try mapping.write(to: pack.appendingPathComponent("dark.json"))
        try mapping.write(to: pack.appendingPathComponent("light.json"))
        try Data("Test license".utf8).write(to: pack.appendingPathComponent("LICENSE.txt"))
        let bundled = try XCTUnwrap(IconCache.themeDirectory(.vscodeIcons))
        let associations = try XCTUnwrap(IconCache.associations(for: .vscodeIcons, light: true))
        try FileManager.default.copyItem(at: bundled.appendingPathComponent("icons/\(associations.folder)"),
                                         to: artwork.appendingPathComponent("sample.png"))
        let entries = try FileManager.default.contentsOfDirectory(at: pack, includingPropertiesForKeys: nil)
        let zip = scratch.appendingPathComponent(version + ".zip")
        try FileArchive.create(entries.map { FileReference($0) }, output: zip, format: .zip, password: "",
                               includeHidden: false, cancel: CancellationFlag())
        return try Data(contentsOf: zip)
    }
}
