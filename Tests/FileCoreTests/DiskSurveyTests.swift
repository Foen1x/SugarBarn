import Darwin
import Foundation
import XCTest
@testable import FileCore

final class DiskSurveyTests: XCTestCase {
    func testKeepingOriginalDoesNotCountSharedCloneBlocksAsReclaimable() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original")
        let clone = root.appendingPathComponent("clone")
        try Data(repeating: 1, count: 65536).write(to: original)
        let result = clonefile(original.path, clone.path, 0)
        if result != 0 && [ENOTSUP, EINVAL].contains(errno) { throw XCTSkip("当前测试卷不支持克隆文件。") }
        XCTAssertEqual(result, 0)
        let survey = try scan(root)
        let group = try XCTUnwrap(survey.groups.first)
        let preview = survey.removalPreview(keeping: [group.id: ["original"]])
        XCTAssertEqual(preview.count, 1)
        XCTAssertEqual(preview.bytes, 0)
    }
    func testFoldersCountBlocksOnceAndDuplicateFilesAreVerified() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let left = try FileOperations.create(in: root, name: "A", isDirectory: true)
        let right = try FileOperations.create(in: root, name: "B", isDirectory: true)
        let contents = Data(repeating: 1, count: 8192)
        let original = left.appendingPathComponent("original")
        try contents.write(to: original)
        try contents.write(to: right.appendingPathComponent("copy"))
        try Data(repeating: 2, count: contents.count).write(to: right.appendingPathComponent("same-size"))
        try FileManager.default.linkItem(at: original, to: right.appendingPathComponent("alias"))
        let survey = try scan(root)

        XCTAssertEqual(survey.children(of: "").map(\.path).sorted(), ["A", "B"])
        XCTAssertEqual(survey.folders[""]?.files, 4)
        XCTAssertEqual(survey.groups.count, 1)
        XCTAssertEqual(survey.groups.first?.copies.map(\.path), ["A/original", "B/copy"])
        XCTAssertEqual(survey.folders[""]?.bytes, try blocks(root, left, right, original, right.appendingPathComponent("copy"),
                                                            right.appendingPathComponent("same-size")))
    }

    func testDifferentResourceForksDoNotGroupAsDuplicates() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("one")
        let second = root.appendingPathComponent("two")
        for file in [first, second] { try Data("same data".utf8).write(to: file) }
        try setFork("A", at: first)
        try setFork("B", at: second)
        XCTAssertTrue(try scan(root).groups.isEmpty)

        try setFork("A", at: second)
        let matching = try scan(root)
        XCTAssertEqual(matching.groups.first?.copies.count, 2)
        try setFork("C", at: second)
        let group = try XCTUnwrap(matching.groups.first)
        let result = try matching.removeDuplicates(keeping: [group.id: ["one"]], cancel: CancellationFlag())
        XCTAssertTrue(result.removed.isEmpty)
        XCTAssertNotNil(result.failures["two"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testCleanupRequiresKeeperAndRejectsInvalidSelectionBeforeTouchingFiles() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var files: [URL] = []
        for (index, text) in ["some bytes", "same two", "some bytes", "same two"].enumerated() {
            let url = root.appendingPathComponent(UUID().uuidString + "-copy-\(index)")
            try Data(text.utf8).write(to: url)
            files.append(url)
        }
        let survey = try scan(root)
        let first = try XCTUnwrap(survey.groups.first)
        let second = try XCTUnwrap(survey.groups.last)
        XCTAssertEqual(survey.removalPreview(keeping: [:]).count, 0)
        XCTAssertThrowsError(try survey.removeDuplicates(keeping: [first.id: [first.copies[0].path], second.id: ["absent"]],
                                                         cancel: CancellationFlag()))
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        let outcome = try survey.removeDuplicates(keeping: [first.id: [first.copies[0].path]], cancel: CancellationFlag())
        XCTAssertEqual(outcome.removed.count, 1)
        XCTAssertTrue(outcome.failures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(first.copies[0].path).path))
        let record = try XCTUnwrap(outcome.removed.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.original.path))
        _ = try FileOperations.restore(record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.original.path))
    }

    func testPackageAndOrdinaryPathsShareAllocationAccounting() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = try FileOperations.create(in: root, name: "Example.app", isDirectory: true)
        let original = root.appendingPathComponent("regular")
        try Data(repeating: 1, count: 8192).write(to: original)
        try FileManager.default.linkItem(at: original, to: package.appendingPathComponent("linked"))
        let hidden = package.appendingPathComponent(".hidden")
        try Data(repeating: 2, count: 8192).write(to: hidden)

        XCTAssertEqual(try scan(root).folders[""]?.bytes, try blocks(root, package, original))
        let all = try DiskSurvey.scan(root: FileReference(root, follow: true), includeHidden: true, cancel: CancellationFlag())
        XCTAssertEqual(all.folders[""]?.bytes, try blocks(root, package, original, hidden))
        XCTAssertTrue(all.groups.isEmpty)
    }

    private func fixture() throws -> URL {
        try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
    }

    private func scan(_ root: URL) throws -> DiskSurvey {
        try DiskSurvey.scan(root: FileReference(root, follow: true), includeHidden: false, cancel: CancellationFlag())
    }

    private func setFork(_ text: String, at url: URL) throws {
        let data = Data(text.utf8)
        let outcome = url.withUnsafeFileSystemRepresentation { path in
            data.withUnsafeBytes { setxattr(path!, "com.apple.ResourceFork", $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        }
        if outcome != 0 { throw posixError(errno, url) }
    }

    private func blocks(_ urls: URL...) throws -> Int64 {
        try urls.reduce(0) { total, url in
            var info = stat()
            guard url.withUnsafeFileSystemRepresentation({ lstat($0!, &info) }) == 0 else { throw posixError(errno, url) }
            return total + info.st_blocks * 512
        }
    }
}
