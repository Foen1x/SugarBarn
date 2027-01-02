import AppKit
import XCTest
@testable import SugarBarn

@MainActor
final class ShortcutBindingTests: XCTestCase {
    func testLookupAllBindingsAndExplicitReplacement() async throws {
        var settings = Library.shared.settings
        settings.shortcuts = nil
        settings.keys = .mac
        let undo = try XCTUnwrap(Library.shared.shortcutActions.first { $0.id == "undo" })
        XCTAssertEqual(settings.effectiveShortcuts(undo, global: false).map(\.binding.label), ["⌥⌘Z", "⌘Z"])
        for label in ["⌘Z", "cmd+z", "Command Z", "⌘⌥Z", "option-cmd-z"] {
            XCTAssertTrue(settings.matches(undo, query: label, modified: false))
        }
        XCTAssertFalse(settings.matches(undo, query: "ctrl+z", modified: false))
        settings.shortcuts = ["undo": .init("z", [.option, .command])]
        XCTAssertFalse(settings.matches(undo, query: "⌘Z", modified: true))
        settings.shortcuts = ["undo": .unassigned]
        XCTAssertTrue(settings.effectiveShortcuts(undo, global: true).isEmpty)
        settings.shortcuts = nil
        XCTAssertTrue(settings.matches(undo, query: "⌘Z", modified: false))
        settings.keys = .windows
        for (id, queries) in ["trash": ["forward delete", "⌘⌫"], "open": ["Return", "⌘↓"], "rename": ["F2"], "clearSearch": ["Esc"]] {
            for query in queries { XCTAssertTrue(settings.matchesShortcut(try XCTUnwrap(.init(query: query)), action: id)) }
        }
    }

    func testWorkspaceRenameKeepsOwnerAndClipboardScopeRequiresRegistration() async throws {
        let library = Library.shared
        let old = library.namedWorkspaces
        defer { library.namedWorkspaces = old }
        let id = UUID()
        let owner = "workspace.\(id)"
        library.namedWorkspaces = [NamedWorkspace(id: id, name: "one", snapshot: .init(tabs: [], active: 0))]
        var prefs = Preferences()
        let key = ShortcutBinding("f8")
        prefs.shortcuts = [owner: key, "gitStatus": key]
        let initial = library.shortcutConflicts(in: prefs)
        library.namedWorkspaces[0].name = "two"
        XCTAssertEqual(initial, library.shortcutConflicts(in: prefs))
        XCTAssertEqual(library.shortcutActions(for: key, using: prefs).first { $0.id == owner }?.title, "two")
        let clipboard = try XCTUnwrap(library.shortcutActions.first { $0.id == ClipboardHotKey.action })
        XCTAssertEqual(prefs.effectiveShortcuts(clipboard, global: true).first?.scope, "全局")
        XCTAssertTrue(prefs.effectiveShortcuts(clipboard, global: false).first?.scope.contains("应用内") == true)
    }

    func testPresetCollisionUsesStableIDsAndDoesNotWrite() async throws {
        let library = Library.shared
        let saved = library.settings
        defer { library.settings = saved }
        library.settings.keys = .mac
        library.settings.shortcuts = ["gitStatus": .init("f2"), "checksum": .init("f2")]
        var next = library.settings
        next.keys = .windows
        XCTAssertEqual(library.newShortcutConflicts(next).count, 2)
        XCTAssertThrowsError(try library.updateShortcuts { $0.keys = .windows })
        XCTAssertEqual(library.settings.keys, .mac)
        XCTAssertEqual(Set(library.shortcutActions(for: .init("f2"), using: next).map(\.id)), ["gitStatus", "checksum", "rename"])
    }
}
