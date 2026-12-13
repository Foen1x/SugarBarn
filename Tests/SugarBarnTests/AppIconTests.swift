import Foundation
import XCTest
@testable import SugarBarn

final class AppIconTests: XCTestCase {
    func testOldPreferencesKeepTheirValuesAndDefaultToSugarBarn() throws {
        let oldSettings = Data("""
        {
            "startup": "上次工作区",
            "keys": "Windows",
            "terminalShortcut": "⌃⌥T",
            "hidden": true,
            "extensions": false,
            "checkboxes": true
        }
        """.utf8)
        let settings = try JSONDecoder().decode(Preferences.self, from: oldSettings)

        XCTAssertEqual(settings.selectedAppIcon, .sugarBarn)
        XCTAssertEqual(settings.selectedTheme, .standard)
        XCTAssertEqual(settings.startup, .workspace)
        XCTAssertEqual(settings.keys, .windows)
        XCTAssertEqual(settings.terminalShortcut, .t)
        XCTAssertTrue(settings.hidden)
        XCTAssertFalse(settings.extensions)
        XCTAssertTrue(settings.checkboxes)
    }

    func testEverySelectableIconRoundTripsAndHasArtwork() throws {
        XCTAssertEqual(AppIcon.allCases, [
            .sugarBarn, .sugarCube, .fileTrays, .doubleDoors, .directoryTree,
            .dualPane, .directory, .dropStack, .terminal, .remoteTransfer
        ])
        for icon in AppIcon.allCases {
            let settings = Preferences(appIcon: icon)
            let encoded = try JSONEncoder().encode(settings)
            let restored = try JSONDecoder().decode(Preferences.self, from: encoded)

            XCTAssertEqual(restored.selectedAppIcon, icon)
            XCTAssertNotNil(icon.image, icon.rawValue)
        }
    }
}
