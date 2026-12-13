import AppKit
import XCTest
@testable import SugarBarn

final class ClipboardHistoryTests: XCTestCase {
    @MainActor
    func testClipboardPersistsFullTextAndRestoresItsRepresentations() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "History.sqlite3")
        let pasteboard = NSPasteboard.withUniqueName()
        let item = NSPasteboardItem()
        let text = String(repeating: "a", count: 1200) + " Résumé 中文"
        item.setString(text, forType: .string)
        item.setString("<b>Résumé</b>", forType: .html)
        XCTAssertTrue(pasteboard.writeObjects([item]))
        let captured = try XCTUnwrap(ClipboardSnapshot(pasteboard: pasteboard))

        let archive = ClipboardArchive(file: file)
        try await archive.record(captured)
        try await archive.record(captured)
        let reopened = ClipboardArchive(file: file)
        let matches = try await reopened.entries(matching: "RESUME 中文")
        XCTAssertEqual(matches.count, 1)
        XCTAssertFalse(matches[0].preview.contains("Résumé"))
        let payload = try await reopened.snapshot(id: matches[0].id)
        let restored = try XCTUnwrap(payload)
        let destination = NSPasteboard.withUniqueName()
        XCTAssertTrue(restored.copy(to: destination))
        XCTAssertEqual(destination.string(forType: .string), text)
        XCTAssertEqual(destination.string(forType: .html), "<b>Résumé</b>")

        try await reopened.remove(id: matches[0].id)
        let afterDelete = try await reopened.entries(matching: "")
        XCTAssertTrue(afterDelete.isEmpty)
        try await archive.record(captured)
        try await reopened.clear()
        let afterClear = try await archive.entries(matching: "")
        XCTAssertTrue(afterClear.isEmpty)
    }

    @MainActor
    func testClipboardPreservesFileOrderAndIgnoresConcealedItems() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        let files = [URL(fileURLWithPath: "/tmp/第一.txt"), URL(fileURLWithPath: "/tmp/second.txt")]
        XCTAssertTrue(pasteboard.writeObjects(files.map { $0 as NSURL }))
        let captured = try XCTUnwrap(ClipboardSnapshot(pasteboard: pasteboard))
        XCTAssertEqual(captured.kind, .files)
        let destination = NSPasteboard.withUniqueName()
        XCTAssertTrue(captured.copy(to: destination))
        XCTAssertEqual(destination.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], files)

        pasteboard.clearContents()
        let protected = NSPasteboardItem()
        protected.setString("test fixture", forType: .string)
        protected.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        XCTAssertTrue(pasteboard.writeObjects([protected]))
        XCTAssertNil(ClipboardSnapshot(pasteboard: pasteboard))
    }
}
