import Darwin
import Foundation
import XCTest
@testable import FileCore

final class DirectorySyncTests: XCTestCase {
    func testMirrorToCaseSensitiveVolumeRemovesOnlyTheExtraSpelling() throws {
        guard let volumePath = ProcessInfo.processInfo.environment["MACOSPLORER_CASE_SENSITIVE_VOLUME"], !volumePath.isEmpty else {
            throw XCTSkip("需要通过 MACOSPLORER_CASE_SENSITIVE_VOLUME 提供区分大小写的 APFS 测试卷。")
        }
        let fixture = try Fixture()
        let volume = URL(fileURLWithPath: volumePath, isDirectory: true)
        let left = fixture.left
        let right = try FileOperations.create(in: volume, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: right) }
        let key = URLResourceKey.volumeSupportsCaseSensitiveNamesKey
        try requireCaseInsensitive(left)
        XCTAssertEqual(try right.resourceValues(forKeys: [key]).volumeSupportsCaseSensitiveNames, true)
        let kept = Data("common".utf8)
        try kept.write(to: left.appendingPathComponent("Report.txt"))
        try kept.write(to: right.appendingPathComponent("Report.txt"))
        try Data("extra".utf8).write(to: right.appendingPathComponent("report.txt"))

        func preview(_ mode: DirectorySync.Mode) throws -> DirectorySync {
            try DirectorySync.preview(left: FileReference(left, follow: true), right: FileReference(right, follow: true),
                                      mode: mode, history: fixture.base.appendingPathComponent("history"), cancel: CancellationFlag())
        }

        let reverse = try preview(.mirrorLeft)
        let blocked = try XCTUnwrap(reverse.rows.first { $0.path == "report.txt" })
        XCTAssertEqual(blocked.action, .copy(.right))
        XCTAssertNotNil(blocked.issue)

        let forward = try preview(.mirrorRight)
        let extra = try XCTUnwrap(forward.rows.first { $0.path == "report.txt" })
        XCTAssertEqual(extra.action, .remove(.right))
        XCTAssertNil(extra.issue)
        XCTAssertThrowsError(try forward.apply([extra.path: .remove(.right)], confirmRemovals: false, cancel: CancellationFlag()))
        let result = try forward.apply([extra.path: .remove(.right)], confirmRemovals: true, cancel: CancellationFlag())
        XCTAssertTrue(result.failures.isEmpty, String(describing: result.failures))
        XCTAssertEqual(result.completed, [extra.path])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: right.path), ["Report.txt"])
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("Report.txt")), kept)
        XCTAssertTrue(try preview(.mirrorRight).rows.isEmpty)
    }

    func testCaseOnlyFolderRenamePreservesTargetInodeAndUpdatesHistory() throws {
        let fixture = try Fixture()
        try requireCaseInsensitive(fixture.left)
        for root in [fixture.left, fixture.right] {
            let folder = try FileOperations.create(in: root, name: "FOLDER", isDirectory: true)
            try Data("invoice".utf8).write(to: folder.appendingPathComponent("note"))
        }
        _ = try fixture.preview(.bidirectional).apply([:], confirmRemovals: false, cancel: CancellationFlag())
        let oldFolder = fixture.right.appendingPathComponent("FOLDER")
        let oldObject = try FileIdentity(oldFolder)
        let oldNote = try FileIdentity(oldFolder.appendingPathComponent("note"))
        _ = try FileOperations.rename(fixture.left.appendingPathComponent("FOLDER"), name: "folder")
        let preview = try fixture.preview(.bidirectional)
        XCTAssertEqual(preview.rows.map(\.path), ["folder"])
        let row = try XCTUnwrap(preview.rows.first)
        XCTAssertEqual(row.rightPath, "FOLDER")
        XCTAssertEqual(row.action, .copy(.left))
        XCTAssertFalse(preview.isDestructive(row, action: .copy(.left)))
        let report = try preview.apply([row.path: .copy(.left)], confirmRemovals: false, cancel: CancellationFlag())
        XCTAssertEqual(report.completed, [row.path])
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.right.path), ["folder"])
        let renamed = fixture.right.appendingPathComponent("folder")
        XCTAssertTrue(try FileIdentity(renamed).sameObject(as: oldObject))
        XCTAssertEqual(try FileIdentity(renamed.appendingPathComponent("note")), oldNote)
        XCTAssertTrue(try fixture.preview(.bidirectional).rows.isEmpty)
        try Data("follow-up edit".utf8).write(to: renamed.appendingPathComponent("note"))
        XCTAssertEqual(try fixture.preview(.bidirectional).rows.first?.action, .copy(.right))
    }

    func testCaseRenameAndOppositeEditRequireExplicitReplacement() throws {
        let fixture = try Fixture()
        try requireCaseInsensitive(fixture.left)
        let left = fixture.left.appendingPathComponent("NOTE")
        let right = fixture.right.appendingPathComponent("NOTE")
        for file in [left, right] { try Data("original".utf8).write(to: file) }
        _ = try fixture.preview(.bidirectional).apply([:], confirmRemovals: false, cancel: CancellationFlag())
        _ = try FileOperations.rename(right, name: "note")
        try Data("edited".utf8).write(to: left)
        let preview = try fixture.preview(.bidirectional)
        XCTAssertEqual(preview.rows.count, 1)
        let row = try XCTUnwrap(preview.rows.first)
        XCTAssertNil(row.action)
        XCTAssertTrue(preview.isDestructive(row, action: .copy(.left)))
        XCTAssertThrowsError(try preview.apply([row.path: .copy(.left)], confirmRemovals: false, cancel: CancellationFlag()))
        XCTAssertEqual(try Data(contentsOf: fixture.right.appendingPathComponent("note")), Data("original".utf8))
        let report = try preview.apply([row.path: .copy(.left)], confirmRemovals: true, cancel: CancellationFlag())
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.right.path), ["NOTE"])
        XCTAssertEqual(try Data(contentsOf: right), Data("edited".utf8))
        XCTAssertTrue(try fixture.preview(.bidirectional).rows.isEmpty)
    }

    private func requireCaseInsensitive(_ path: URL) throws {
        if try path.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames != false {
            throw XCTSkip("大小写保留且不敏感的卷名测试需要对应文件系统")
        }
    }

    func testResourceForkAndDataChangesOnOppositeSidesRequireResolution() throws {
        let fixture = try Fixture()
        let left = fixture.left.appendingPathComponent("document")
        let right = fixture.right.appendingPathComponent("document")
        for url in [left, right] { try Data("original".utf8).write(to: url) }
        func writeFork(_ url: URL, _ value: String) {
            let result = Data(value.utf8).withUnsafeBytes { bytes in
                setxattr(url.path, "com.apple.ResourceFork", bytes.baseAddress, bytes.count, 0, XATTR_NOFOLLOW)
            }
            XCTAssertEqual(result, 0)
        }
        for url in [left, right] { writeFork(url, "old fork") }
        let first = try fixture.preview(.bidirectional)
        XCTAssertTrue(first.rows.isEmpty)
        _ = try first.apply([:], confirmRemovals: false, cancel: CancellationFlag())
        writeFork(left, "new fork")
        try Data("right modified".utf8).write(to: right)
        let changed = try fixture.preview(.bidirectional)
        let conflict = try XCTUnwrap(changed.rows.first)
        XCTAssertNil(conflict.action)
        XCTAssertEqual(conflict.resolution(taking: .left), .copy(.left))
        XCTAssertEqual(try changed.apply([conflict.path: .copy(.left)], confirmRemovals: false,
                                         cancel: CancellationFlag()).completed, [conflict.path])
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("..namedfork/rsrc")), Data("new fork".utf8))
    }
    func testBidirectionalHistoryDistinguishesOneSidedAndConcurrentEdits() throws {
        let fixture = try Fixture()
        let left = fixture.left.appendingPathComponent("shared.txt")
        let right = fixture.right.appendingPathComponent("shared.txt")
        try Data("original".utf8).write(to: left)
        try Data("original".utf8).write(to: right)
        let first = try fixture.preview(.bidirectional)
        XCTAssertTrue(first.rows.isEmpty)
        XCTAssertFalse(try first.apply([:], confirmRemovals: false, cancel: CancellationFlag()).cancelled)

        try Data("changed".utf8).write(to: left)
        let next = try fixture.preview(.bidirectional)
        XCTAssertNotNil(next.lastSync)
        XCTAssertEqual(next.rows.first?.action, .copy(.left))
        XCTAssertEqual(try next.apply(["shared.txt": .copy(.left)], confirmRemovals: false, cancel: CancellationFlag()).completed,
                       ["shared.txt"])
        XCTAssertEqual(try Data(contentsOf: right), try Data(contentsOf: left))

        try Data("another-left".utf8).write(to: left)
        try Data("another-right".utf8).write(to: right)
        let conflict = try fixture.preview(.bidirectional)
        let row = try XCTUnwrap(conflict.rows.first)
        XCTAssertNil(row.action)
        XCTAssertEqual(row.resolution(taking: .right), .copy(.right))
        XCTAssertEqual(try conflict.apply([row.path: row.resolution(taking: .right)], confirmRemovals: false,
                                          cancel: CancellationFlag()).completed, [row.path])
        XCTAssertEqual(try Data(contentsOf: right), try Data(contentsOf: left))
        XCTAssertTrue(try fixture.preview(.bidirectional).rows.isEmpty)
    }

    func testMirrorSeparatesRemovalsAndRejectsStalePreview() throws {
        let fixture = try Fixture()
        let name = UUID().uuidString + ".txt"
        let retained = fixture.right.appendingPathComponent(name)
        try Data("target-only".utf8).write(to: retained)
        let source = fixture.left.appendingPathComponent("incoming.txt")
        try Data("source".utf8).write(to: source)

        let preview = try fixture.preview(.mirrorRight)
        let row = try XCTUnwrap(preview.rows.first { $0.path == name })
        XCTAssertEqual(row.action, .remove(.right))
        XCTAssertTrue(preview.isDestructive(row, action: .remove(.right)))
        XCTAssertThrowsError(try preview.apply([name: .remove(.right)], confirmRemovals: false, cancel: CancellationFlag()))
        try Data("changed externally".utf8).write(to: retained)
        XCTAssertThrowsError(try preview.apply([name: .remove(.right), "incoming.txt": .copy(.left)],
                                               confirmRemovals: true, cancel: CancellationFlag()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.right.appendingPathComponent("incoming.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: retained.path))
    }

    func testDeletingFolderWithEditedChildRequiresChoosingItsResolution() throws {
        let fixture = try Fixture()
        for root in [fixture.left, fixture.right] {
            let directory = try FileOperations.create(in: root, name: "folder", isDirectory: true)
            try Data("previous".utf8).write(to: directory.appendingPathComponent("child.txt"))
        }
        let initial = try fixture.preview(.bidirectional)
        _ = try initial.apply([:], confirmRemovals: false, cancel: CancellationFlag())
        try FileManager.default.removeItem(at: fixture.left.appendingPathComponent("folder"))
        try Data("edited".utf8).write(to: fixture.right.appendingPathComponent("folder/child.txt"))
        let changed = try fixture.preview(.bidirectional)
        XCTAssertEqual(changed.rows.first { $0.path == "folder" }?.action, .remove(.right))
        let child = try XCTUnwrap(changed.rows.first { $0.path == "folder/child.txt" })
        XCTAssertNil(child.action)
        XCTAssertThrowsError(try changed.apply(["folder": .remove(.right)], confirmRemovals: true, cancel: CancellationFlag()))
        let report = try changed.apply([child.path: .copy(.right)], confirmRemovals: false, cancel: CancellationFlag())
        XCTAssertEqual(report.completed, [child.path])
        XCTAssertEqual(try Data(contentsOf: fixture.left.appendingPathComponent(child.path)), Data("edited".utf8))
    }

    func testHistoryInsideOneRootIsExcludedFromBothSides() throws {
        let fixture = try Fixture()
        let history = fixture.left.appendingPathComponent(".history")
        let targetHistory = try FileOperations.create(in: fixture.right, name: ".history", isDirectory: true)
        try Data("unrelated".utf8).write(to: targetHistory.appendingPathComponent("local.txt"))
        let first = try fixture.preview(.mirrorRight, history: history)
        XCTAssertTrue(first.rows.isEmpty)
        let report = try first.apply([:], confirmRemovals: false, cancel: CancellationFlag())
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertTrue(try fixture.preview(.mirrorRight, history: history).rows.isEmpty)
    }

    func testChangedDescendantConflictsWithOppositeDirectoryReplacement() throws {
        let fixture = try Fixture()
        for root in [fixture.left, fixture.right] {
            let folder = try FileOperations.create(in: root, name: "shared", isDirectory: true)
            try Data("previous".utf8).write(to: folder.appendingPathComponent("note.txt"))
        }
        _ = try fixture.preview(.bidirectional).apply([:], confirmRemovals: false, cancel: CancellationFlag())
        let source = fixture.left.appendingPathComponent("shared")
        try FileManager.default.removeItem(at: source)
        try Data("replacement".utf8).write(to: source)
        try Data("new child content".utf8).write(to: fixture.right.appendingPathComponent("shared/note.txt"))

        let preview = try fixture.preview(.bidirectional)
        let row = try XCTUnwrap(preview.rows.first)
        XCTAssertEqual(preview.rows.map(\.path), ["shared"])
        XCTAssertNil(row.action)
        XCTAssertTrue(row.replacesType)
        XCTAssertEqual(row.right?.descendants, 1)
    }

    func testCopyingChildRecordsAutomaticallyCreatedParentForLaterRemoval() throws {
        let fixture = try Fixture()
        let folder = try FileOperations.create(in: fixture.left, name: "folder", isDirectory: true)
        try Data("copy".utf8).write(to: folder.appendingPathComponent("note.txt"))
        let first = try fixture.preview(.bidirectional)
        XCTAssertEqual(try first.apply(["folder/note.txt": .copy(.left)], confirmRemovals: false,
                                       cancel: CancellationFlag()).completed, ["folder/note.txt"])
        try FileManager.default.removeItem(at: folder)

        let second = try fixture.preview(.bidirectional)
        XCTAssertEqual(second.rows.map(\.path), ["folder", "folder/note.txt"])
        XCTAssertTrue(second.rows.allSatisfy { $0.action == .remove(.right) })
    }

    func testConfirmedMirrorDeletesTargetOnlyTreeAndKeepsCopies() throws {
        let fixture = try Fixture()
        let suffix = UUID().uuidString
        let directory = "macosplorer-sync-folder-" + suffix
        let file = "macosplorer-sync-file-" + suffix
        let folder = try FileOperations.create(in: fixture.right, name: directory, isDirectory: true)
        try Data("extra".utf8).write(to: folder.appendingPathComponent(file))
        try Data("source".utf8).write(to: fixture.left.appendingPathComponent("keep.txt"))

        let preview = try fixture.preview(.mirrorRight)
        let selection = Dictionary(uniqueKeysWithValues: preview.rows.compactMap { row in row.action.map { (row.path, $0) } })
        let report = try preview.apply(selection, confirmRemovals: true, cancel: CancellationFlag())
        XCTAssertTrue(report.failures.isEmpty, String(describing: report.failures))
        XCTAssertEqual(report.completed, ["keep.txt", directory + "/" + file, directory])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(try Data(contentsOf: fixture.right.appendingPathComponent("keep.txt")), Data("source".utf8))
        XCTAssertTrue(try fixture.preview(.bidirectional).rows.isEmpty)
    }

    private final class Fixture {
        let base: URL
        let left: URL
        let right: URL

        init() throws {
            base = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
            left = try FileOperations.create(in: base, name: "left", isDirectory: true)
            right = try FileOperations.create(in: base, name: "right", isDirectory: true)
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        func preview(_ mode: DirectorySync.Mode, history: URL? = nil) throws -> DirectorySync {
            try DirectorySync.preview(left: FileReference(left, follow: true), right: FileReference(right, follow: true),
                                      mode: mode, history: history ?? base.appendingPathComponent("history"),
                                      cancel: CancellationFlag())
        }
    }
}
