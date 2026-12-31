import AppKit
import CoreServices
import FinderFavoritesBridge
import Foundation
import Observation

struct FinderFavorite: Identifiable, Equatable, Sendable {
    let id: String
    let url: URL
    let name: String
}

enum FinderFavoritesError: LocalizedError {
    case unavailable
    case cannotEditFirstItem
    case mutationFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: "无法读取访达收藏。"
        case .cannotEditFirstItem: "无法在当前位置保留访达收藏的顺序。"
        case .mutationFailed(let action): "无法\(action)访达收藏。"
        }
    }
}

@MainActor
@Observable
final class FinderFavorites {
    static let shared = FinderFavorites()

    private(set) var items: [FinderFavorite] = []
    private(set) var error: String?

    private init() {
        refresh()
        // The shared instance, its observer and its main run loop timer live for the process lifetime.
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        _ = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func refresh() {
        do {
            let next = try Self.readItems()
            error = nil
            if next != items { items = next }
        } catch {
            self.error = error.localizedDescription
            if !items.isEmpty { items = [] }
        }
    }

    func add(_ url: URL, after target: FinderFavorite? = nil) throws {
        let folder = url.resolvingSymlinksInPath()
        guard Self.isFolder(folder) else { throw FinderFavoritesError.mutationFailed("增加此项目到") }
        let state = try Self.snapshot()
        let snapshot = state.entries
        guard !snapshot.isEmpty else { throw FinderFavoritesError.unavailable }
        guard !snapshot.contains(where: { Self.samePath($0.url, folder) }) else { return }
        let index = target.flatMap { Self.index(of: $0.url, in: snapshot) } ?? snapshot.count - 1
        guard index >= 0 else { throw FinderFavoritesError.unavailable }
        let anchor = snapshot[index].item
        guard SBInsertFavorite(state.list, anchor, folder as CFURL, nil) else {
            throw FinderFavoritesError.mutationFailed("增加")
        }
        refresh()
    }

    func remove(_ favorite: FinderFavorite) throws {
        let state = try Self.snapshot()
        let snapshot = state.entries
        guard let entry = snapshot.first(where: { Self.samePath($0.url, favorite.url) }) else { return }
        guard SBRemoveFavorite(state.list, entry.item) else {
            throw FinderFavoritesError.mutationFailed("移除")
        }
        refresh()
    }

    func rename(_ favorite: FinderFavorite, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let state = try Self.snapshot()
        let snapshot = state.entries
        guard let entry = snapshot.first(where: { Self.samePath($0.url, favorite.url) }) else { return }
        // Passing the existing item as its own anchor updates the display name in place.
        guard SBInsertFavorite(state.list, entry.item, entry.url as CFURL, trimmed as CFString) else {
            throw FinderFavoritesError.mutationFailed("重命名")
        }
        refresh()
    }

    func move(_ favorite: FinderFavorite, beside target: FinderFavorite, after: Bool) throws {
        let state = try Self.snapshot()
        let snapshot = state.entries
        guard let sourceIndex = snapshot.firstIndex(where: { Self.samePath($0.url, favorite.url) }),
              let targetIndex = snapshot.firstIndex(where: { Self.samePath($0.url, target.url) }),
              sourceIndex != targetIndex else { return }
        let source = snapshot[sourceIndex].item
        var remaining = snapshot
        remaining.remove(at: sourceIndex)
        guard let adjustedTarget = remaining.firstIndex(where: { Self.samePath($0.url, target.url) }) else { return }
        let desiredIndex = adjustedTarget + (after ? 1 : 0)
        guard desiredIndex > 0 else { throw FinderFavoritesError.cannotEditFirstItem }
        let anchor = remaining[desiredIndex - 1].item
        guard SBMoveFavorite(state.list, source, anchor) else {
            throw FinderFavoritesError.mutationFailed("移动")
        }
        refresh()
    }

    func addFromPanel() {
        let panel = NSOpenPanel()
        panel.title = "增加访达收藏"
        panel.prompt = "增加"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            for url in panel.urls {
                do { try add(url) }
                catch { showError("无法增加访达收藏", error.localizedDescription) }
            }
        }
    }

    private struct Entry {
        let item: LSSharedFileListItem
        let url: URL
    }

    private struct ListSnapshot {
        let list: LSSharedFileList
        let entries: [Entry]
    }

    private static func readItems() throws -> [FinderFavorite] {
        let entries = try snapshot().entries
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard isFolder(entry.url) else { return nil }
            let path = entry.url.resolvingSymlinksInPath().path
            guard seen.insert(path).inserted else { return nil }
            let displayName = SBCopyFavoriteName(entry.item) as String? ?? ""
            return FinderFavorite(id: path, url: entry.url, name: displayName.isEmpty ? entry.url.lastPathComponent : displayName)
        }
    }

    private static func snapshot() throws -> ListSnapshot {
        guard let list = SBCreateFinderFavorites(), let snapshot = SBCopyFavoritesSnapshot(list) else {
            throw FinderFavoritesError.unavailable
        }
        let entries = (snapshot as NSArray).compactMap { object -> Entry? in
            guard let item = SBFavoriteItem(object as AnyObject), let url = SBCopyFavoriteURL(item) else { return nil }
            return Entry(item: item, url: url as URL)
        }
        return ListSnapshot(list: list, entries: entries)
    }

    private static func index(of url: URL, in entries: [Entry]) -> Int? {
        entries.firstIndex { samePath($0.url, url) }
    }

    private static func samePath(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.resolvingSymlinksInPath().path == rhs.resolvingSymlinksInPath().path
    }

    private static func isFolder(_ url: URL) -> Bool {
        guard url.isFileURL,
              let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else { return false }
        return values.isDirectory == true && values.isPackage != true
    }
}
