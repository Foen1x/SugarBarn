import Foundation
import SwiftUI
import XCTest
@testable import SugarBarn

final class AppThemeTests: XCTestCase {
    func testWorkspaceStyleIsIndependentOfPaletteAndTabBarUnderline() throws {
        let defaultData = try JSONEncoder().encode(Preferences())
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: defaultData) as? [String: Any])
        XCTAssertNil(keys["workspaceStyle"])
        XCTAssertNil(keys["tabBarUnderline"])
        let oldSettings = try JSONDecoder().decode(Preferences.self, from: defaultData)
        XCTAssertEqual(oldSettings.selectedWorkspaceStyle, .macOS)
        XCTAssertEqual(oldSettings.selectedTabBarUnderline, .none)
        XCTAssertEqual(WorkspaceStyle.allCases.map(\.title), ["MacOS", "Windows Fluent UI"])
        XCTAssertEqual(TabBarUnderline.allCases.map(\.title), ["无", "每行", "最后一行"])

        for style in WorkspaceStyle.allCases {
            for theme in AppTheme.allCases {
                for mode in TabBarUnderline.allCases {
                    let original = Preferences(workspaceStyle: style, tabBarUnderline: mode, theme: theme)
                    let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(original))
                    XCTAssertEqual(restored.selectedWorkspaceStyle, style)
                    XCTAssertEqual(restored.selectedTheme, theme)
                    XCTAssertEqual(restored.tabBarUnderline, mode)
                }
            }
        }
    }

    func testLegacyTabUnderlineSwitchPreservesTheAppearance() throws {
        let data = try JSONEncoder().encode(Preferences(tabBarRows: 3, workspaceStyle: .fluent))
        var keys = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for enabled in [false, true] {
            keys["tabBarUnderline"] = enabled
            let settings = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: keys))
            XCTAssertEqual(settings.selectedTabBarUnderline, enabled ? .lastRow : .none)
            XCTAssertEqual(settings.maximumTabBarRows, 3)
            XCTAssertEqual(settings.selectedWorkspaceStyle, .fluent)
        }
    }

    @MainActor
    func testFluentGridPaintResetsWhenSwitchingBackAndReusingItems() {
        for item in [IconItem(), CompactListItem()] {
            item.loadView()
            item.styleMode = .fluent
            item.isSelected = true
            XCTAssertEqual(item.view.layer?.cornerRadius, 4)
            XCTAssertGreaterThan(item.view.layer?.borderWidth ?? 0, 0)
            item.styleMode = .macOS
            item.paint()
            XCTAssertEqual(item.view.layer?.cornerRadius, 6)
            XCTAssertEqual(item.view.layer?.borderWidth, 0)
            XCTAssertNil(item.view.layer?.borderColor)
            item.styleMode = .fluent
            item.isSelected = false
            item.hovered = true
            XCTAssertNotNil(item.view.layer?.backgroundColor)
            item.prepareForReuse()
            XCTAssertFalse(item.hovered)
            XCTAssertNil(item.view.layer?.backgroundColor)
        }
    }

    @MainActor
    func testFluentMultiSelectionInvalidatesJoinedEdgesAndUsesNormalText() {
        let frame = NSRect(x: 0, y: 0, width: 320, height: 27)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let row = FileTableRow(frame: frame)
        window.contentView?.addSubview(row)
        defer { row.removeFromSuperview() }
        row.styleMode = .fluent
        row.isSelected = true
        row.isEmphasized = true
        XCTAssertEqual(row.interiorBackgroundStyle, .normal)
        row.needsDisplay = false
        row.isNextRowSelected = true
        XCTAssertTrue(row.needsDisplay)
        row.needsDisplay = false
        row.isPreviousRowSelected = true
        XCTAssertTrue(row.needsDisplay)
        row.needsDisplay = false
        row.isNextRowSelected = false
        XCTAssertTrue(row.needsDisplay)
    }

    func testThemePreferencesRoundTripIndependentlyOfTheAppIcon() throws {
        XCTAssertEqual(AppTheme.allCases.count, 6)
        XCTAssertNil(AppTheme.standard.palette)
        XCTAssertNil(AppTheme.standard.colorScheme)
        XCTAssertEqual(AppTheme.night.colorScheme, .dark)

        for theme in AppTheme.allCases {
            let original = Preferences(appIcon: .terminal, theme: theme)
            let encoded = try JSONEncoder().encode(original)
            let restored = try JSONDecoder().decode(Preferences.self, from: encoded)

            XCTAssertEqual(restored.selectedTheme, theme)
            XCTAssertEqual(restored.selectedAppIcon, .terminal)
            if theme != .standard { XCTAssertNotNil(theme.palette) }
        }
    }
}
