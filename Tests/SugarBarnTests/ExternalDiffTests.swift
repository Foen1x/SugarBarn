import FileCore
import Foundation
import XCTest
@testable import SugarBarn

final class ExternalDiffTests: XCTestCase {
    @MainActor
    func testReorderedCompletionsStopRetryAndClosing() async throws {
        let a = DiffEndpoint(URL(fileURLWithPath: "/"), source: .right)
        let b = DiffEndpoint(URL(fileURLWithPath: "/tmp"), source: .left)
        let original = DiffInput(base: a, compared: b, textMode: true)
        let model = ExternalComparison(original)
        typealias Response = CheckedContinuation<ExternalComparison.Result, Error>
        var launches = 0
        @MainActor func run() async throws -> (flag: CancellationFlag, response: Response, task: Task<Void, Never>) {
            let ready = expectation(description: "execution started")
            var pending: (CancellationFlag, Response)?
            let task = model.start(execute: { _, flag in
                try await withCheckedThrowingContinuation { continuation in
                    pending = (flag, continuation)
                    ready.fulfill()
                }
            }, launch: { _, _ in launches += 1 })
            await fulfillment(of: [ready], timeout: 2)
            let (flag, response) = try XCTUnwrap(pending)
            return (flag, response, task)
        }
        let first = try await run()
        model.input = .init(base: b, compared: a, textMode: true)
        XCTAssertTrue(first.flag.isCancelled)
        let second = try await run()
        second.response.resume(returning: .output("B"))
        await second.task.value
        first.response.resume(returning: .output("A"))
        await first.task.value
        XCTAssertEqual(model.state, .finished("B"))
        model.input = original
        XCTAssertEqual(model.state, .idle)
        let previous = try await run()
        model.input.textMode = false
        model.input = original
        let stopped = try await run()
        previous.response.resume(throwing: CancellationError())
        await previous.task.value
        XCTAssertEqual(model.state, .running)
        model.invalidate(stopped: true)
        XCTAssertEqual(model.state, .stopped)
        let retry = try await run()
        stopped.response.resume(returning: .output("late"))
        retry.response.resume(returning: .output("latest"))
        await stopped.task.value
        await retry.task.value
        XCTAssertEqual(model.state, .finished("latest"))
        model.input.selectedTool = URL(fileURLWithPath: "/usr/bin/diff")
        XCTAssertEqual(model.state, .idle)
        let closed = try await run()
        model.invalidate()
        closed.response.resume(returning: .launch([]))
        await closed.task.value
        XCTAssertEqual(launches, 0)
        XCTAssertEqual(model.state, .idle)
    }

    @MainActor
    func testChangedSharedToolDiscardsCompletionAndReleasesProgress() async {
        let model = ExternalComparison(.init())
        var launches = 0
        let task = model.start(execute: { _, _ in .launch([]) },
                               launch: { _, _ in launches += 1 }, isCurrent: { false })
        await task.value
        XCTAssertEqual(launches, 0)
        XCTAssertEqual(model.state, .idle)
    }

    @MainActor
    func testRightPaneRemainsBaseWithASelectionOnEachSide() async throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let left = try FileEntry(FileOperations.create(in: root, name: "left", isDirectory: false))
        let right = try FileEntry(FileOperations.create(in: root, name: "right", isDirectory: false))
        let browser = Browser()
        browser.openTab(LocationReference(root))
        browser.toggleSplit()
        let second = try XCTUnwrap(browser.tab.right)
        for _ in 0..<150 where browser.tab.left.rows.count < 2 || second.rows.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        browser.tab.left.selection = [left.id]
        second.selection = [right.id]
        browser.tab.onRight = true
        browser.externalDiffCommand().perform()
        guard case .diff(let items) = browser.developerToolRequest?.tool else { return XCTFail() }
        XCTAssertEqual(items.map(\.source), [.right, .left])
        XCTAssertEqual(items.map { $0.file.location.url.lastPathComponent }, ["right", "left"])
    }

    func testComparisonValidatesResolvedObjectsAndTypes() throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let other = try FileOperations.create(in: root, name: "two dirs", isDirectory: true)
        let file = try FileOperations.create(in: root, name: "text", isDirectory: false)
        var input = DiffInput(base: .init(root, source: .left), compared: .init(other, source: .right))
        XCTAssertEqual(try input.paths().count, 2)
        input.compared = .init(root, source: .manual)
        XCTAssertThrowsError(try input.paths())
        input.compared = .init(file, source: .manual)
        XCTAssertThrowsError(try input.paths())
        XCTAssertThrowsError(try ExternalDiffTool.text(file, compared: [], systemDiff: false, cancel: CancellationFlag()))
    }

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
        let empty = try ExternalDiffTool.text(URL(fileURLWithPath: "/usr/bin/true"), compared: [first, second],
                                              systemDiff: false, cancel: CancellationFlag())
        XCTAssertTrue(empty.contains("无法判断"))
        try Data("left value\n".utf8).write(to: second)
        let same = try ExternalDiffTool.text(URL(fileURLWithPath: "/usr/bin/diff"), compared: [first, second],
                                             systemDiff: true, cancel: CancellationFlag())
        XCTAssertTrue(same.contains("一致"))
        XCTAssertFalse(ExternalDiffTool.isExecutable(root))
    }
}
