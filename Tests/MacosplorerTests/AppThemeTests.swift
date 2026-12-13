import Foundation
import SwiftUI
import XCTest
@testable import Macosplorer

final class AppThemeTests: XCTestCase {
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
