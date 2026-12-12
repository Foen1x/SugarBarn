import Foundation
import Darwin
import XCTest
@testable import FileCore

final class DirectoryComparisonTests: XCTestCase {
    func testContentVerificationDetectsOpaquePackageAndResourceForkChanges() throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let left = root.appendingPathComponent("left")
        let right = root.appendingPathComponent("right")
        let leftPackage = left.appendingPathComponent("Example.app")
        let rightPackage = right.appendingPathComponent("Example.app")
        try manager.createDirectory(at: leftPackage, withIntermediateDirectories: true)
        try manager.createDirectory(at: rightPackage, withIntermediateDirectories: true)
        let leftPayload = try file("payload", "left", in: leftPackage)
        let rightPayload = try file("payload", "rght", in: rightPackage)
        let a = try file("fork.txt", "same data", in: left)
        let b = try file("fork.txt", "same data", in: right)
        for (url, contents) in [(a, "left"), (b, "rght")] {
            let result = Data(contents.utf8).withUnsafeBytes {
                setxattr(url.path, "com.apple.ResourceFork", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            XCTAssertEqual(result, 0)
        }
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        for url in [leftPayload, rightPayload, leftPackage, rightPackage, a, b] {
            try manager.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
        }
        let leftReference = FileReference(left, follow: true)
        let rightReference = FileReference(right, follow: true)
        let metadata = try DirectoryComparison.compare(left: leftReference, right: rightReference,
                                                       verifyContents: false, cancel: CancellationFlag())
        XCTAssertTrue(metadata.differences.isEmpty)
        let verified = try DirectoryComparison.compare(left: leftReference, right: rightReference,
                                                       verifyContents: true, cancel: CancellationFlag())
        XCTAssertEqual(verified.differences.map(\.path), ["Example.app", "fork.txt"])
        XCTAssertTrue(verified.differences.allSatisfy { $0.kind == .content })
        XCTAssertNotNil(verified.updateIssue(try XCTUnwrap(verified.differences.first), toRight: true))
    }

    func testUpdateThroughNewReadOnlyParentRestoresItsPermissions() throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        let left = root.appendingPathComponent("left")
        let right = root.appendingPathComponent("right")
        let sourceParent = left.appendingPathComponent("parent")
        let targetParent = right.appendingPathComponent("parent")
        defer {
            for folder in [sourceParent, targetParent] {
                try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            }
            try? manager.removeItem(at: root)
        }
        try manager.createDirectory(at: sourceParent, withIntermediateDirectories: true)
        try manager.createDirectory(at: right, withIntermediateDirectories: false)
        _ = try file("report.txt", "selected", in: sourceParent)
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: sourceParent.path)
        let comparison = try DirectoryComparison.compare(left: FileReference(left, follow: true),
            right: FileReference(right, follow: true), verifyContents: false, cancel: CancellationFlag())
        let plan = comparison.updatePlan(selected: ["parent", "parent/report.txt"], toRight: true)
        for path in plan.paths { _ = try plan.apply(path: path, cancel: CancellationFlag()) }
        XCTAssertEqual(try FileIdentity(targetParent).mode & 0o777, 0o555)
        XCTAssertEqual(try String(contentsOf: targetParent.appendingPathComponent("report.txt"), encoding: .utf8), "selected")
    }

    func testCaseInsensitiveTargetFlagsAliasedParentBeforeEnqueue() throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        if try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == true {
            throw XCTSkip("The fixture needs a case-insensitive target volume")
        }
        let left = try FileOperations.create(in: root, name: "left", isDirectory: true)
        let right = try FileOperations.create(in: root, name: "right", isDirectory: true)
        let project = try FileOperations.create(in: left, name: "Project", isDirectory: true)
        _ = try file("report.txt", "selected", in: project)
        _ = try FileOperations.create(in: right, name: "project", isDirectory: true)
        let comparison = try DirectoryComparison.compare(left: FileReference(left, follow: true),
            right: FileReference(right, follow: true), verifyContents: false, cancel: CancellationFlag())
        let child = try XCTUnwrap(comparison.differences.first { $0.path == "Project/report.txt" })
        XCTAssertEqual(comparison.updateIssue(child, toRight: true), "目标已存在大小写不同的同名路径")
        XCTAssertTrue(comparison.updatePlan(selected: [child.path], toRight: true).paths.isEmpty)
    }

    func testMixedVolumeUpdateBlocksBothCaseVariantsAndTheirDescendants() throws {
        let manager = FileManager.default
        let fixture = try XCTUnwrap(ProcessInfo.processInfo.environment["MACOSPLORER_CASE_SENSITIVE_VOLUME"] ??
            manager.temporaryDirectory.path)
        let source = URL(fileURLWithPath: fixture, isDirectory: true)
        let insensitive = manager.temporaryDirectory
        let key: Set<URLResourceKey> = [.volumeSupportsCaseSensitiveNamesKey]
        guard try source.resourceValues(forKeys: key).volumeSupportsCaseSensitiveNames == true,
              try insensitive.resourceValues(forKeys: key).volumeSupportsCaseSensitiveNames == false else {
            throw XCTSkip("Set MACOSPLORER_CASE_SENSITIVE_VOLUME to a writable case-sensitive mount on a case-insensitive system")
        }
        let left = try FileOperations.create(in: source, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: left) }
        let right = try FileOperations.create(in: insensitive, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: right) }
        for (name, child) in [("Design", "first.txt"), ("design", "second.txt")] {
            let folder = try FileOperations.create(in: left, name: name, isDirectory: true)
            _ = try file(child, child, in: folder)
        }
        _ = try file("independent.txt", "safe", in: left)
        let target = try FileOperations.create(in: right, name: "Design", isDirectory: true)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
        let comparison = try DirectoryComparison.compare(left: FileReference(left, follow: true),
            right: FileReference(right, follow: true), verifyContents: false, cancel: CancellationFlag())
        let collisionPaths = Set(["Design", "design", "Design/first.txt", "design/second.txt"])
        let blocked = comparison.differences.filter { collisionPaths.contains($0.path) }
        XCTAssertEqual(Set(blocked.map(\.path)), collisionPaths)
        for row in blocked {
            XCTAssertEqual(comparison.updateIssue(row, toRight: true), "来源有大小写不同的同名路径，目标卷无法区分")
        }
        let plan = comparison.updatePlan(selected: Set(comparison.differences.map(\.path)), toRight: true)
        XCTAssertEqual(plan.paths, ["independent.txt"])
        for path in plan.paths { _ = try plan.apply(path: path, cancel: CancellationFlag()) }
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: target.path).isEmpty)
        XCTAssertEqual(try FileIdentity(target).mode & 0o777, 0o700)
    }

    func testRelativeComparisonContentVerificationAndSelectiveUpdate() throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let left = try FileOperations.create(in: root, name: "left", isDirectory: true)
        let right = try FileOperations.create(in: root, name: "right", isDirectory: true)
        let sourceFolder = try FileOperations.create(in: left, name: "project", isDirectory: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sourceFolder.path)
        _ = try file("checked.txt", "included", in: sourceFolder)
        _ = try file("unchecked.txt", "excluded", in: sourceFolder)
        _ = try file("different.txt", "new metadata and content", in: left)
        let different = try file("different.txt", "old", in: right)
        let targetOnly = try file("keep.txt", "target only", in: right)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try file("verify.txt", "left", in: left, modified: date)
        let verify = try file("verify.txt", "rght", in: right, modified: date)
        let leftRef = FileReference(left, follow: true)
        let rightRef = FileReference(right, follow: true)

        let quick = try DirectoryComparison.compare(left: leftRef, right: rightRef, verifyContents: false, cancel: CancellationFlag())
        XCTAssertFalse(quick.differences.contains { $0.path == "verify.txt" })
        let thorough = try DirectoryComparison.compare(left: leftRef, right: rightRef, verifyContents: true, cancel: CancellationFlag())
        let differences = Dictionary(uniqueKeysWithValues: thorough.differences.map { ($0.path, $0.kind) })
        XCTAssertEqual(differences["project/checked.txt"], .leftOnly)
        XCTAssertEqual(differences["keep.txt"], .rightOnly)
        XCTAssertEqual(differences["different.txt"], .metadata)
        XCTAssertEqual(differences["verify.txt"], .content)

        let plan = thorough.updatePlan(selected: ["project/checked.txt", "keep.txt", "verify.txt", "different.txt"], toRight: true)
        XCTAssertEqual(Set(plan.paths), ["verify.txt", "different.txt", "project/checked.txt"])
        for path in plan.paths {
            guard case .finished = try plan.apply(path: path, cancel: CancellationFlag()) else {
                return XCTFail("Update did not finish for \(path)")
            }
        }
        XCTAssertEqual(try String(contentsOf: verify, encoding: .utf8), "left")
        XCTAssertEqual(try String(contentsOf: different, encoding: .utf8), "new metadata and content")
        XCTAssertEqual(try String(contentsOf: targetOnly, encoding: .utf8), "target only")
        XCTAssertEqual(try String(contentsOf: right.appendingPathComponent("project/checked.txt"), encoding: .utf8), "included")
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("project/unchecked.txt").path))
        XCTAssertEqual(try FileIdentity(right.appendingPathComponent("project")).mode & 0o777, 0o700)

        let reversePlan = thorough.updatePlan(selected: ["keep.txt"], toRight: false)
        guard case .finished = try reversePlan.apply(path: "keep.txt", cancel: CancellationFlag()) else {
            return XCTFail("Could not update from right to left")
        }
        XCTAssertEqual(try String(contentsOf: left.appendingPathComponent("keep.txt"), encoding: .utf8), "target only")
    }

    func testUpdateRejectsChangedDestinationAndDirectoryLink() throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let left = try FileOperations.create(in: root, name: "left", isDirectory: true)
        let right = try FileOperations.create(in: root, name: "right", isDirectory: true)
        let outside = try FileOperations.create(in: root, name: "outside", isDirectory: true)
        let folder = try FileOperations.create(in: left, name: "folder", isDirectory: true)
        _ = try file("child.txt", "new", in: folder)
        let rightRef = FileReference(right, follow: true)
        let leftRef = FileReference(left, follow: true)
        let comparison = try DirectoryComparison.compare(left: leftRef, right: rightRef, verifyContents: false, cancel: CancellationFlag())
        let plan = comparison.updatePlan(selected: ["folder/child.txt"], toRight: true)
        try FileManager.default.createSymbolicLink(at: right.appendingPathComponent("folder"), withDestinationURL: outside)
        XCTAssertThrowsError(try plan.apply(path: "folder/child.txt", cancel: CancellationFlag()))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)

        let reversed = try DirectoryComparison.compare(left: leftRef, right: rightRef, verifyContents: false, cancel: CancellationFlag())
        XCTAssertTrue(reversed.updatePlan(selected: ["folder", "folder/child.txt"], toRight: true).paths.isEmpty)
    }

    private func file(_ name: String, _ contents: String, in folder: URL, modified: Date? = nil) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
        return url
    }
}
