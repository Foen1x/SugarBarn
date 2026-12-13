import Foundation
import XCTest
@testable import FileCore

final class FolderSizeTests: XCTestCase {
    func testMeasuresNestedAndHiddenFilesWithoutFollowingLinks() throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try FileOperations.create(in: root, name: "folder", isDirectory: true)
        let nested = try FileOperations.create(in: folder, name: "nested", isDirectory: true)
        let outside = root.appendingPathComponent("outside.txt")
        try Data(repeating: 1, count: 11).write(to: outside)
        try Data(repeating: 2, count: 3).write(to: folder.appendingPathComponent("file.txt"))
        try Data(repeating: 3, count: 7).write(to: nested.appendingPathComponent(".hidden"))
        try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("outside"), withDestinationURL: outside)

        let size = try FolderSize.measure(folder, cancel: CancellationFlag())
        XCTAssertEqual(size.bytes, 10)
        XCTAssertFalse(size.incomplete)

        let entries = try DirectoryReader.entries(in: root, showHidden: false)
        XCTAssertEqual(DirectorySort.size.order(entries, ascending: true, folderSizes: [folder.path: size.bytes]).map(\.name),
                       ["folder", "outside.txt"])
        let cancelled = CancellationFlag()
        cancelled.cancel()
        XCTAssertThrowsError(try FolderSize.measure(folder, cancel: cancelled)) { XCTAssertTrue($0 is CancellationError) }
    }
}
