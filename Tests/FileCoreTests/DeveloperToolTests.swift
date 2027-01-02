import Foundation
import XCTest
@testable import FileCore

final class DeveloperToolTests: XCTestCase {
    func testFilterUsesBothNamesAndFindsExistingAncestorAfterRemoval() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entries = try GitWorkingTree.parse(Data("R  renamed\0OLD\0UU merge\0 D gone/sub/file\0".utf8)).entries
        let tree = GitWorkingTree(repository: root, scope: root, branch: nil, entries: entries)
        XCTAssertEqual(tree.filtered(path: "old", conflictsOnly: false).first?.path, "renamed")
        XCTAssertEqual(tree.filtered(path: "renamed", conflictsOnly: false).count, 1)
        XCTAssertEqual(tree.filtered(path: "", conflictsOnly: true).map(\.path), ["merge"])
        XCTAssertTrue(tree.filtered(path: "old", conflictsOnly: true).isEmpty)
        XCTAssertEqual(tree.destination(for: entries[2])?.url.path, root.path)
        XCTAssertTrue(tree.destination(for: entries[2])?.parent == true)
    }

    func testGitLocationStopsAtReplacedParentButCanSelectALinkItself() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try fixture()
        defer { try? FileManager.default.removeItem(at: outside) }
        let parent = root.appendingPathComponent("gone")
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: outside)
        try Data("unrelated".utf8).write(to: outside.appendingPathComponent("file"))
        let entries = try GitWorkingTree.parse(Data(" D gone/file\0?? gone\0".utf8)).entries
        let tree = GitWorkingTree(repository: root, scope: root, branch: nil, entries: entries)
        XCTAssertEqual(tree.destination(for: entries[0])?.url.path, root.path)
        XCTAssertEqual(tree.destination(for: entries[0])?.parent, true)
        XCTAssertEqual(tree.destination(for: entries[1])?.url.path, parent.path)
        XCTAssertEqual(tree.destination(for: entries[1])?.parent, false)
    }

    func testRealGitRepositoryReportsScopedStagedUnstagedRenamedAndUntrackedPaths() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let inside = try FileOperations.create(in: root, name: "中文目录", isDirectory: true)
        let oldPath = "中文目录/旧 名.md"
        let newPath = "中文目录/新\n名.md"
        XCTAssertThrowsError(try GitWorkingTree.read(FileReference(root), cancel: CancellationFlag()))
        try git(["init", "--quiet", "--initial-branch=main"], root)
        XCTAssertTrue(try GitWorkingTree.read(FileReference(root), cancel: CancellationFlag()).entries.isEmpty)
        for path in [oldPath, "中文目录/edited", "outside"] {
            try Data(("initial content for " + path + "\n").utf8).write(to: root.appendingPathComponent(path))
        }
        try git(["add", "."], root)
        try git(["-c", "user.name=SugarBarn Test", "-c", "user.email=test@example.invalid",
                 "-c", "commit.gpgSign=false", "commit", "--quiet", "-m", "initial"], root)
        try git(["mv", "--", oldPath, newPath], root)
        try Data("modified\n".utf8).write(to: inside.appendingPathComponent("edited"))
        try git(["add", "--", "中文目录/edited"], root)
        try Data("also unstaged\n".utf8).write(to: inside.appendingPathComponent("edited"))
        try Data("outside\n".utf8).write(to: root.appendingPathComponent("outside"))
        try Data("untracked\n".utf8).write(to: inside.appendingPathComponent("new file"))

        let status = try GitWorkingTree.read(FileReference(inside, follow: true), cancel: CancellationFlag())
        XCTAssertTrue(try FileIdentity(status.repository).sameObject(as: FileIdentity(root)))
        XCTAssertEqual(status.branch, "main")
        XCTAssertEqual(Set(status.entries.map(\.path)), [newPath, "中文目录/edited", "中文目录/new file"])
        XCTAssertEqual(status.entries.first { $0.path == newPath }?.previousPath, oldPath)
        let edited = try XCTUnwrap(status.entries.first { $0.path.hasSuffix("/edited") })
        XCTAssertEqual(edited.index, "M")
        XCTAssertEqual(edited.workingTree, "M")
        try git(["rm", "--cached", "-f", "--", "中文目录/edited"], root)
        let stagedDelete = try GitWorkingTree.read(FileReference(inside, follow: true), cancel: CancellationFlag())
        let samePath = stagedDelete.entries.filter { $0.path == "中文目录/edited" }
        XCTAssertEqual(samePath.count, 2)
        XCTAssertEqual(Set(samePath.map(\.id)).count, 2)
    }

    func testChecksumsMatchReferenceVectorsAndRejectReplacedFile() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("abc.txt")
        try Data("abc".utf8).write(to: file)
        let reference = FileReference(file)
        XCTAssertEqual(try FileChecksum.sha256.compute(reference, cancel: CancellationFlag()),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(try FileChecksum.sha512.compute(reference, cancel: CancellationFlag()),
                       "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
                       + "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("prior"))
        try Data("abc".utf8).write(to: file)
        XCTAssertThrowsError(try FileChecksum.sha256.compute(reference, cancel: CancellationFlag()))
    }

    func testGitMarksBothAddedAndBothDeletedAsConflicts() throws {
        let records = Data("## main\0AA added\0DD deleted\0AM ordinary\0".utf8)
        let parsed = try GitWorkingTree.parse(records)
        XCTAssertEqual(parsed.entries.map(\.isConflict), [true, true, false])
    }

    private func git(_ args: [String], _ directory: URL) throws {
        let result = try CommandExecution.run(URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-C", directory.path] + args, environment: ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1",
              "GIT_CONFIG_GLOBAL": "/dev/null", "LC_ALL": "C"], timeout: 10, cancel: CancellationFlag())
        guard result.code == 0 else { throw FileProblem(String(decoding: result.error, as: UTF8.self)) }
    }

    private func fixture() throws -> URL {
        try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
    }
}
