import AppKit
import XCTest
@testable import SugarBarn

final class LocalFileDragTests: XCTestCase {
    @MainActor
    func testFileDragPublishesStandardURLsAndKeepsStackType() throws {
        let urls = [
            URL(fileURLWithPath: "/tmp/带 空格#%.txt", isDirectory: false),
            URL(fileURLWithPath: "/tmp/测试目录", isDirectory: true)
        ]
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let items = urls.map { FileDragSelection.writer(for: $0) }
        XCTAssertTrue(pasteboard.writeObjects(items))
        let received = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(received, urls)
        XCTAssertEqual(items.map { $0.string(forType: .init(FileDragSelection.stackType)) }, urls.map(\.path))
    }
}
