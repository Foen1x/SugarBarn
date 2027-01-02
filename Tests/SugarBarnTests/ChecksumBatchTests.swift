import Foundation
import os
import FileCore
import XCTest
@testable import SugarBarn

@MainActor
final class ChecksumBatchTests: XCTestCase {
    private func waitForBatch(_ batch: ChecksumBatch) async throws {
        for _ in 0..<500 where batch.current != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(batch.current)
    }

    func testExpectedFormatAndInvalidation() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("initial".utf8).write(to: file)
        let batch = ChecksumBatch(files: [FileReference(file)])
        batch.start(.sha256)
        try await waitForBatch(batch)
        XCTAssertEqual(batch.verdict, "待核对")
        batch.expected = " \n" + (try XCTUnwrap(batch.rows.first?.hash)).uppercased() + "\t"
        XCTAssertEqual(batch.verdict, "一致")
        batch.expected = String(repeating: "0", count: 64)
        XCTAssertEqual(batch.verdict, "不一致")
        batch.expected = String(repeating: "g", count: 64)
        XCTAssertTrue(batch.verdict.contains("格式"))
        batch.start(.sha512)
        try await waitForBatch(batch)
        batch.expected = try XCTUnwrap(batch.rows.first?.hash)
        XCTAssertEqual(batch.expected.count, 128)
        XCTAssertEqual(batch.verdict, "一致")
        try Data("longer content".utf8).write(to: file)
        DirectoryChanges.shared.submit(.init(paths: [file]))
        XCTAssertTrue(batch.verdict.contains("变化"))
        XCTAssertTrue(batch.copyResults().isEmpty)
    }

    func testMixedBatchRetryKeepsIndexAndSuccess() async throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let files = try ["one", "two", "three"].map { name in
            let dir = try FileOperations.create(in: root, name: name, isDirectory: true)
            let file = dir.appendingPathComponent("dup\n.txt")
            try Data(name.utf8).write(to: file)
            return FileReference(file)
        }
        let count = OSAllocatedUnfairLock(initialState: [String: Int]())
        let batch = ChecksumBatch(files: files) { algorithm, file, cancel in
            let name = file.location.url.deletingLastPathComponent().lastPathComponent
            let n = count.withLock { counts in counts[name, default: 0] += 1; return counts[name]! }
            if n == 1 && name == "two" { throw FileProblem("failed") }
            if n == 1 && name == "three" { while !cancel.isCancelled { Thread.sleep(forTimeInterval: 0.002) }; try cancel.check() }
            return try algorithm.computeVersioned(file, cancel: cancel)
        }
        batch.start(.sha256)
        for _ in 0..<500 where count.withLock({ $0["three"] }) == nil { try await Task.sleep(for: .milliseconds(5)) }
        batch.stop()
        XCTAssertEqual(batch.failures, 1)
        XCTAssertEqual(batch.successes, 1)
        XCTAssertEqual(batch.copyResults().split(separator: "\n").count, 1)
        batch.start(.sha256, retry: true)
        XCTAssertEqual(batch.successes, 1)
        XCTAssertEqual(batch.failures, 0, "The previous failure is pending again")
        XCTAssertNil(batch.rows[1].error)
        try await waitForBatch(batch)
        XCTAssertEqual(batch.rows.map(\.id), [0,1,2])
        XCTAssertEqual(batch.successes, 3)
        XCTAssertEqual(count.withLock { $0["one"] }, 1)
        XCTAssertTrue(batch.copyResults().contains("dup\\n.txt"))
    }
}
