import AppKit
import FileCore
import SwiftUI
import XCTest
@testable import SugarBarn

final class WorkspaceTabLayoutTests: XCTestCase {
    func testExactFitDoesNotReserveOverflowControls() {
        let widths: [CGFloat] = [100, 150, 120, 100]
        let exact = WorkspaceTabLayout(tabWidths: widths, activeIndex: 0, width: 678, maximumRows: 1)
        XCTAssertEqual(exact.rows, [0..<4])

        let narrower = WorkspaceTabLayout(tabWidths: widths, activeIndex: 0, width: 677, maximumRows: 1)
        XCTAssertEqual(narrower.rows, [0..<3])
    }

    func testRowsWrapBeforeOverflowAndUseFullWidthBelowTitle() {
        let widths: [CGFloat] = Array(repeating: 150, count: 12)
        let twoRows = WorkspaceTabLayout(tabWidths: widths, activeIndex: 0, width: 630, maximumRows: 2)
        XCTAssertEqual(twoRows.rows, [0..<2, 2..<5])

        let threeRows = WorkspaceTabLayout(tabWidths: widths, activeIndex: 0, width: 630, maximumRows: 3)
        XCTAssertEqual(threeRows.rows, [0..<2, 2..<5, 5..<8])

        let allFit = WorkspaceTabLayout(tabWidths: Array(widths.prefix(8)), activeIndex: 7, width: 630, maximumRows: 3)
        XCTAssertEqual(allFit.rows, [0..<2, 2..<5, 5..<8])

        let fewTabs = WorkspaceTabLayout(tabWidths: Array(widths.prefix(2)), activeIndex: 1, width: 630, maximumRows: 3)
        XCTAssertEqual(fewTabs.rows, [0..<2])
    }

    func testHiddenSelectionAppearsInOrderAndResizingRestoresAllTabs() {
        let widths: [CGFloat] = [120, 120, 170, 135, 185, 159, 175, 105]
        let narrow = WorkspaceTabLayout(tabWidths: widths, activeIndex: 6, width: 630, maximumRows: 1)
        XCTAssertEqual(narrow.rows, [5..<7])
        XCTAssertEqual(Array(widths.indices.filter { !narrow.visible.contains($0) }), [0, 1, 2, 3, 4, 7])

        let moreRows = WorkspaceTabLayout(tabWidths: widths, activeIndex: 7, width: 630, maximumRows: 2)
        XCTAssertEqual(moreRows.rows, [3..<5, 5..<8])

        let wide = WorkspaceTabLayout(tabWidths: widths, activeIndex: 7, width: 1450, maximumRows: 1)
        XCTAssertEqual(wide.rows, [0..<8])
    }

    func testTabRowPreferenceDefaultsToOneAndStaysWithinSupportedRange() {
        var preferences = Preferences()
        XCTAssertEqual(preferences.maximumTabBarRows, 1)
        preferences.tabBarRows = 0
        XCTAssertEqual(preferences.maximumTabBarRows, 1)
        preferences.tabBarRows = 4
        XCTAssertEqual(preferences.maximumTabBarRows, 3)
    }

    @MainActor
    func testRenderedTabBarWrapsAgainAfterShrinkingTheWindow() async throws {
        _ = NSApplication.shared
        let browser = Browser()
        let previousRows = browser.settings.tabBarRows
        browser.library.settings.tabBarRows = 3
        defer { browser.library.settings.tabBarRows = previousRows }

        let longNames = [String(repeating: "项目文件夹", count: 8), String(repeating: "W", count: 40)]
        browser.tabs = longNames.map { name in
            let url = URL(fileURLWithPath: "/" + name, isDirectory: true)
            return BrowserTab(initial: .init(location: LocationReference(url)), hidden: false, observing: false)
        }
        browser.tabs += (0..<10).map { _ in BrowserTab(initial: .init(location: nil), hidden: false, observing: false) }
        browser.activeID = try XCTUnwrap(browser.tabs.last?.id)
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            WorkspaceTabBar(browser: browser)
            Spacer(minLength: 0)
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 630, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        func tabControls(in view: NSView) -> [TabDropTarget.Control] {
            if let tab = view as? TabDropTarget.Control { return [tab] }
            return view.subviews.flatMap(tabControls)
        }

        func checkLayout(width: CGFloat, rows: Int, expectedTitle: String? = nil) async throws {
            window.setContentSize(NSSize(width: width, height: 200))
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                let controls = tabControls(in: host)
                let rowCenters = Set(controls.map { $0.convert($0.bounds, to: host).midY.rounded() })
                if host.bounds.width == width, rowCenters.count == rows, controls.contains(where: \.selected),
                   expectedTitle == nil || controls.contains(where: { $0.title == expectedTitle }) { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Expected \(rows) visible tab rows at width \(width), got a host width of \(host.bounds.width)")
        }

        try await checkLayout(width: 630, rows: 3)
        try await checkLayout(width: 1700, rows: 1)
        let controls = tabControls(in: host)
        for name in longNames {
            let control = try XCTUnwrap(controls.first { $0.title == name })
            XCTAssertEqual(control.bounds.width, 150)
            XCTAssertEqual(control.bounds.height, 20)
            XCTAssertEqual(control.lineBreakMode, .byTruncatingTail)
        }
        let renamed = String(repeating: "新名称", count: 10)
        browser.tabs[0].left.navigate(LocationReference(URL(fileURLWithPath: "/" + renamed, isDirectory: true)))
        try await checkLayout(width: 1700, rows: 1, expectedTitle: renamed)
        let updated = try XCTUnwrap(tabControls(in: host).first { $0.tab === browser.tabs[0] })
        XCTAssertEqual(updated.title, renamed)
        XCTAssertEqual(updated.bounds.width, 150)
        try await checkLayout(width: 630, rows: 3)
    }
}
