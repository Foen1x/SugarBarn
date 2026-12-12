import FileCore
import Foundation
import XCTest
@testable import Macosplorer

final class ExternalDiffTests: XCTestCase {
    func testDisplaysExternalDifferenceForPathsWithSpacesAndCJK() throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let first = root.appendingPathComponent("左 目录.txt")
        let second = root.appendingPathComponent("右 目录.txt")
        try Data("left value\n".utf8).write(to: first)
        try Data("right value\n".utf8).write(to: second)
        let result = try ExternalDiffTool.text(URL(fileURLWithPath: "/usr/bin/diff"), compared: [first, second],
                                               systemDiff: true, cancel: CancellationFlag())
        XCTAssertTrue(result.contains("-left value"))
        XCTAssertTrue(result.contains("+right value"))
        XCTAssertFalse(ExternalDiffTool.isExecutable(root))
    }
}
