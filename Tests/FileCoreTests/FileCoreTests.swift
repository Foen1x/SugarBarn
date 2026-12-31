import Darwin
import Foundation
import XCTest
@testable import FileCore

final class FileCoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func folder(_ name: String, in directory: URL? = nil) throws -> URL {
        try FileOperations.create(in: directory ?? root, name: name, isDirectory: true)
    }

    @discardableResult
    private func file(_ name: String, text: String, in directory: URL? = nil) throws -> URL {
        let url = (directory ?? root).appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func transfer(_ source: URL, _ target: URL, kind: TransferKind = .copy,
                          choice: ConflictChoice? = nil, expected: FileIdentity? = nil) throws -> TransferOutcome {
        try FileOperations.transfer(source, to: target, kind: kind, targetVolume: VolumeReference(target),
                                    cancel: CancellationFlag(), choice: choice, expectedTarget: expected)
    }

    private func finished(_ outcome: TransferOutcome, file: StaticString = #filePath, line: UInt = #line) throws -> TransferResult {
        guard case .finished(let result) = outcome else {
            XCTFail("Expected a completed transfer", file: file, line: line)
            throw FileProblem("Transfer did not finish")
        }
        return result
    }

    func testBatchRenameRulesPreviewAndUndoAcrossNestedPaths() throws {
        let directory = try folder("draft")
        let child = try file("draft.txt", text: "original", in: directory)
        var rules = RenameRules()
        rules.find = "draft"
        rules.replacement = "定稿"
        rules.prefix = "项目-"
        rules.suffix = "-"
        rules.numberItems = true
        rules.firstNumber = 8

        let rows = BatchRename.preview([FileReference(directory), FileReference(child)], rules: rules)
        XCTAssertEqual(rows.map(\.newName), ["项目-定稿-08", "项目-定稿-09.txt"])
        XCTAssertTrue(rows.allSatisfy { $0.issues.isEmpty })
        let outcome = BatchRename.apply(rows)
        XCTAssertTrue(outcome.failures.isEmpty)
        let newDirectory = root.appendingPathComponent("项目-定稿-08")
        let newChild = newDirectory.appendingPathComponent("项目-定稿-09.txt")
        XCTAssertEqual(outcome.resultingPaths(for: [directory, child]), [newDirectory.path, newChild.path])
        XCTAssertEqual(try String(contentsOf: newChild, encoding: .utf8), "original")

        for record in outcome.undoRecords.reversed() { _ = try FileOperations.restore(record) }
        XCTAssertEqual(try String(contentsOf: child, encoding: .utf8), "original")
    }

    func testBatchRenameDetectsInvalidDuplicateAndOccupiedNames() throws {
        let first = try file("x.txt", text: "first")
        let second = try file("xx.txt", text: "second")
        _ = try file("new.txt", text: "occupied")
        let references = [FileReference(first), FileReference(second)]
        var rules = RenameRules()
        rules.find = "x"
        rules.prefix = "new"
        let rows = BatchRename.preview(references, rules: rules)
        XCTAssertEqual(rows.map(\.newName), ["new.txt", "new.txt"])
        XCTAssertTrue(rows.allSatisfy { $0.issues.contains("组内重名") && $0.issues.contains("磁盘已有同名项目") })
        XCTAssertEqual(BatchRename.apply(rows).undoRecords.count, 0)
        rules.prefix = "bad/name"
        XCTAssertTrue(BatchRename.preview(references, rules: rules).allSatisfy { !$0.issues.isEmpty })
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "first")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "second")
    }

    func testBatchRenameRejectsNewConflictAndReplacedSourceAfterPreview() throws {
        let first = try file("a.txt", text: "original")
        let second = try file("b.txt", text: "original")
        let third = try file("c.txt", text: "untouched")
        var rules = RenameRules()
        rules.prefix = "new-"
        let rows = BatchRename.preview([first, second, third].map { FileReference($0) }, rules: rules)
        XCTAssertTrue(rows.allSatisfy { $0.issues.isEmpty })
        let occupied = try file("new-a.txt", text: "occupied")
        _ = try FileOperations.rename(second, name: "kept-b.txt")
        _ = try file("b.txt", text: "replacement")

        let result = BatchRename.apply(rows)
        XCTAssertEqual(result.failures.count, 2)
        XCTAssertEqual(result.undoRecords.count, 1)
        XCTAssertEqual(try String(contentsOf: occupied, encoding: .utf8), "occupied")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "replacement")
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(result.undoRecords.first).current, encoding: .utf8), "untouched")
    }

    func testCollectSixFilesWithSameNameAndKeepOriginals() throws {
        let target = try folder("交付")
        var sources: [URL: String] = [:]
        for index in 1...3 {
            let directory = try folder("来源 \(index)")
            let first = index < 3 ? "报价.pdf" : "说明.pdf"
            sources[try file(first, text: "报价 \(index)", in: directory)] = "报价 \(index)"
            sources[try file("清单 \(index).txt", text: "清单 \(index)", in: directory)] = "清单 \(index)"
        }
        var results: [URL] = []
        for (source, original) in sources {
            let outcome = try transfer(source, target)
            let result: TransferResult
            if case .conflict = outcome { result = try finished(transfer(source, target, choice: .keepBoth)) }
            else { result = try finished(outcome) }
            results.append(result.destination)
            XCTAssertEqual(try String(contentsOf: result.destination), original)
            XCTAssertEqual(try String(contentsOf: source), original)
        }
        XCTAssertEqual(Set(results).count, 6)
        let names = try DirectoryReader.entries(in: target, showHidden: true).map(\.name)
        XCTAssertEqual(names.count, 6)
        XCTAssertTrue(names.contains("报价 (2).pdf"))
    }

    func testReplaceRequiresCurrentTargetAndPreservesOldFileOnConflict() throws {
        let source = try file("契约.txt", text: "新版本")
        let target = try folder("版本")
        let old = try file("契约.txt", text: "旧版本", in: target)
        guard case .conflict(let first) = try transfer(source, target) else { return XCTFail("Missing conflict") }
        XCTAssertTrue(first.canReplace)
        XCTAssertEqual(first.target.size, 9)
        try Data("并发更新".utf8).write(to: old, options: .atomic)
        guard case .conflict(let second) = try transfer(source, target, choice: .replace, expected: first.targetIdentity)
        else { return XCTFail("Replacement must request confirmation again") }
        XCTAssertEqual(try String(contentsOf: old), "并发更新")
        let result = try finished(transfer(source, target, choice: .replace, expected: second.targetIdentity))
        XCTAssertEqual(try String(contentsOf: result.destination), "新版本")
        XCTAssertEqual(try String(contentsOf: source), "新版本")
        XCTAssertEqual(try DirectoryReader.entries(in: target, showHidden: true).count, 1)
    }

    func testDirectoryConflictDoesNotMergeAndCopyPreservesSymbolicLink() throws {
        let source = try folder("资源")
        let target = try folder("交付")
        _ = try folder("资源", in: target)
        let original = try file("原件.txt", text: "内容", in: source)
        let link = source.appendingPathComponent("链接")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        guard case .conflict(let conflict) = try transfer(source, target) else { return XCTFail("Missing conflict") }
        XCTAssertFalse(conflict.canReplace)
        guard case .skipped = try transfer(source, target, choice: .skip) else { return XCTFail("Should skip") }
        let result = try finished(transfer(source, target, choice: .keepBoth))
        XCTAssertEqual(result.destination.lastPathComponent, "资源 (2)")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: result.destination.appendingPathComponent("链接").path), original.path)
        XCTAssertThrowsError(try transfer(source, source, kind: .move))
        let selfLink = root.appendingPathComponent("间接链接")
        try FileManager.default.createSymbolicLink(at: selfLink, withDestinationURL: source)
        XCTAssertThrowsError(try transfer(source, selfLink, kind: .move))
    }

    func testTrashRestoreCollisionLeavesBothContentsAvailable() throws {
        let source = try file("恢复.txt", text: "原始")
        let record = try FileOperations.trash(source)
        addTeardownBlock { try? FileManager.default.removeItem(at: record.current) }
        XCTAssertNil(try FileIdentity.existing(source))
        _ = try file("恢复.txt", text: "新内容")
        XCTAssertThrowsError(try FileOperations.restore(record))
        let alternate = root.appendingPathComponent("恢复（原件）.txt")
        XCTAssertEqual(try FileOperations.restore(record, alternate: alternate).path, alternate.path)
        XCTAssertEqual(try String(contentsOf: source), "新内容")
        XCTAssertEqual(try String(contentsOf: alternate), "原始")
    }

    func testRenameAndMoveUndoCheckIdentity() throws {
        let first = try file("Brand.txt", text: "内容")
        let renamed = try XCTUnwrap(FileOperations.rename(first, name: "brand.txt"))
        XCTAssertEqual(try FileOperations.restore(renamed).lastPathComponent, "Brand.txt")
        let target = try folder("目标")
        let moved = try finished(transfer(first, target, kind: .move))
        let record = try XCTUnwrap(moved.undo)
        try Data("另一个文件".utf8).write(to: moved.destination, options: .atomic)
        XCTAssertThrowsError(try FileOperations.restore(record))
        XCTAssertEqual(try String(contentsOf: moved.destination), "另一个文件")
        XCTAssertNil(try FileIdentity.existing(first))
    }

    func testDirectoryListingSearchPackagesAndCancellation() throws {
        let a = try folder("A")
        let b = try folder("B")
        let package = try folder("Test.app")
        _ = try file("客户 A 的报价.pdf", text: "A", in: a)
        _ = try file("客户 A 的报价.pdf", text: "B", in: b)
        _ = try file("报价.pdf", text: "package", in: package)
        _ = try file(".报价.txt", text: "hidden")
        let entries = try DirectoryReader.entries(in: root, showHidden: false)
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.first { $0.name == package.lastPathComponent }?.browsable, false)
        var matches: [FileEntry] = []
        XCTAssertEqual(try DirectoryReader.search(in: root, query: "报价", showHidden: false, cancel: CancellationFlag()) {
            matches.append(contentsOf: $0); _ = $1
        }, 0)
        XCTAssertEqual(Set(matches.map { $0.url.deletingLastPathComponent().lastPathComponent }), ["A", "B"])
        let cancelled = CancellationFlag()
        cancelled.cancel()
        XCTAssertThrowsError(try DirectoryReader.search(in: root, query: "报价", showHidden: true, cancel: cancelled) { _, _ in })
    }

    func testStreamingListingBoundariesAndCancellation() throws {
        for count in [0, 1, 127, 128, 129, 256, 5_000] {
            let directory = try folder("entries-\(count)")
            for index in 0..<count {
                let entry = directory.appendingPathComponent("item-\(index)")
                if index == 0 {
                    try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: false)
                    _ = try file("nested.txt", text: "nested", in: entry)
                } else {
                    _ = try file("item-\(index)", text: "", in: directory)
                }
            }
            _ = try file(".hidden", text: "", in: directory)
            var streamed: [FileEntry] = []
            let entries = try DirectoryReader.entries(in: directory, showHidden: false, includeDetailMetadata: false) {
                XCTAssertEqual($0.count, 128)
                streamed += $0
            }
            XCTAssertEqual(entries.count, count)
            XCTAssertEqual(Set(entries.map(\.id)).count, count)
            XCTAssertEqual(streamed, Array(entries.prefix(count / 128 * 128)))
            XCTAssertTrue(entries.allSatisfy { $0.url.deletingLastPathComponent().path == directory.path })
            if count == 256 {
                let cancellation = CancellationFlag()
                var callbacks = 0
                XCTAssertThrowsError(try DirectoryReader.entries(in: directory, showHidden: false, cancel: cancellation,
                                                                 includeDetailMetadata: false) { _ in
                    callbacks += 1
                    cancellation.cancel()
                }) { XCTAssertTrue($0 is CancellationError) }
                XCTAssertEqual(callbacks, 1)
            }
        }
        XCTAssertThrowsError(try DirectoryReader.entries(in: root.appendingPathComponent("missing"), showHidden: false,
                                                         includeDetailMetadata: false))
    }

    func testFileCreationRejectsExistingAndIllegalNames() throws {
        let url = try FileOperations.create(in: root, name: "客户 资料.txt", isDirectory: false)
        XCTAssertEqual(try Data(contentsOf: url).count, 0)
        XCTAssertThrowsError(try FileOperations.create(in: root, name: url.lastPathComponent, isDirectory: false))
        for invalid in ["", ".", "..", "a/b"] {
            XCTAssertThrowsError(try FileOperations.create(in: root, name: invalid, isDirectory: false))
        }
    }

    func testCrossVolumeInterruptionAndRetry() throws {
        let mount = try folder("mounted")
        let image = root.appendingPathComponent("transfer.sparseimage")
        try diskImage(["create", "-size", "384m", "-type", "SPARSE", "-fs", "APFS", "-volname", "SugarBarn Test", image.path])
        try diskImage(["attach", "-nobrowse", "-mountpoint", mount.path, image.path])
        defer { try? diskImage(["detach", "-force", mount.path]) }
        let volume = try VolumeReference(mount)
        let first = try file("完成.txt", text: "已经传输")
        let second = root.appendingPathComponent("中途断开.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: second.path, contents: nil))
        let handle = try FileHandle(forWritingTo: second)
        let block = Data(repeating: 73, count: 1024 * 1024)
        for _ in 0..<128 { try handle.write(contentsOf: block) }
        try handle.close()

        XCTAssertEqual(FileOperations.defaultKind(sources: [first], target: mount), .copy)
        _ = try finished(transfer(first, mount, kind: .move))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))

        var detached = false
        XCTAssertThrowsError(try FileOperations.transfer(second, to: mount, kind: .move, targetVolume: volume,
                                                        cancel: CancellationFlag(), onProgress: { _ in
            if !detached {
                do {
                    try self.diskImage(["detach", "-force", mount.path])
                    detached = true
                } catch { XCTFail(error.localizedDescription) }
            }
        }))
        XCTAssertTrue(detached, "The test must detach the image during transfer")
        XCTAssertNil(volume.resolve(mount))
        XCTAssertEqual(try FileIdentity(second).size, 128 * 1024 * 1024)
        try diskImage(["attach", "-nobrowse", "-mountpoint", mount.path, image.path])
        XCTAssertNotNil(volume.resolve(mount))
        XCTAssertEqual(try String(contentsOf: mount.appendingPathComponent(first.lastPathComponent)), "已经传输")
        XCTAssertNil(try FileIdentity.existing(mount.appendingPathComponent(second.lastPathComponent)))
        let retry = try finished(transfer(second, mount, kind: .move))
        XCTAssertEqual(try FileIdentity(retry.destination).size, 128 * 1024 * 1024)
        XCTAssertNil(try FileIdentity.existing(second))
    }

    func testTerminalQuotesUnicodeSpacesAndControlCharactersAsSeparateArguments() throws {
        let paths = ["客户 A 的报价.pdf", "带'引号.txt", "控制\u{1b}[201~\n文本.txt"]
        let input = paths.map(ShellArgument.quote).joined(separator: " ")
        XCTAssertFalse(input.contains("\u{1b}"))
        XCTAssertFalse(input.contains("\n"))
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-fc", "printf '%s\\0' " + input]
        let pipe = Pipe()
        shell.standardOutput = pipe
        try shell.run()
        let bytes = try XCTUnwrap(pipe.fileHandleForReading.readToEnd())
        shell.waitUntilExit()
        XCTAssertEqual(shell.terminationStatus, 0)
        XCTAssertEqual(bytes.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }, paths)
    }

    private func diskImage(_ arguments: [String]) throws {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        tool.arguments = arguments
        let pipe = Pipe()
        tool.standardOutput = pipe
        tool.standardError = pipe
        try tool.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else {
            throw FileProblem(String(decoding: output, as: UTF8.self))
        }
    }

    func testCopyIntoOwnFolderAllowsKeepBothWithoutOfferingReplacement() throws {
        let url = try file("同一文件.txt", text: "内容")
        guard case .conflict(let conflict) = try transfer(url, root) else {
            return XCTFail("Expected the existing source to be reported as a conflict")
        }
        XCTAssertFalse(conflict.canReplace)
        let copy = try finished(transfer(url, root, choice: .keepBoth))
        XCTAssertNotEqual(copy.destination.path, url.path)
        XCTAssertEqual(try String(contentsOf: copy.destination), "内容")
        XCTAssertEqual(try String(contentsOf: url), "内容")
    }

    func testFileReferenceRejectsAReplacementAtTheSamePath() throws {
        let url = try file("指定.txt", text: "旧文件")
        let reference = FileReference(url)
        XCTAssertEqual(try reference.resolve().path, url.path)
        try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("移走的旧文件.txt"))
        _ = try file("指定.txt", text: "新文件")
        XCTAssertThrowsError(try reference.resolve()) { error in
            XCTAssertTrue(error.localizedDescription.contains("已被替换"))
        }
        XCTAssertEqual(try String(contentsOf: url), "新文件")
    }

    func testDirectoryReferenceSurvivesEditsButNotDirectoryReplacement() throws {
        let url = try folder("交付目录")
        let reference = FileReference(url, follow: true)
        _ = try file("新增.txt", text: "内容", in: url)
        XCTAssertEqual(try reference.resolve().path, url.path)
        try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("原交付目录"))
        _ = try folder("交付目录")
        XCTAssertThrowsError(try reference.resolve())
    }
}
