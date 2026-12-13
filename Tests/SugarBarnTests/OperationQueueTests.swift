import FileCore
import Foundation
import XCTest
@testable import SugarBarn

final class OperationQueueTests: XCTestCase {
    @MainActor
    func testDuplicateTransferKeepsTheExistingFileAndChoosesAnUnusedName() async throws {
        let root = try FileOperations.create(in: FileManager.default.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try source("report.txt", in: root)
        let previousCopy = try source("report (2).txt", in: root)
        let center = OperationCenter { _ in
            XCTFail("Duplicates should pick a new name without asking to replace")
            return .cancel
        }
        center.enqueue([original], target: FileReference(root, follow: true), kind: .copy, keepsBothOnConflict: true)
        let job = try XCTUnwrap(center.orderedJobs.first)
        try await waitUntil { !center.running }
        XCTAssertEqual(job.completed, 1)
        let output = try XCTUnwrap(job.items.first?.destination)
        XCTAssertEqual(output.lastPathComponent, "report (3).txt")
        XCTAssertEqual(try Data(contentsOf: output), try Data(contentsOf: original.source.url))
        XCTAssertEqual(try String(contentsOf: previousCopy.source.url, encoding: .utf8), "report (2).txt")
    }

    @MainActor
    func testCancellingArchivePublicationCleansStagingAndRetriesOnlyPendingEntries() async throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let first = try source("first.txt", in: root)
        let second = try source("second.txt", in: root)
        let archive = root.appendingPathComponent("fixture.zip")
        let destination = try FileOperations.create(in: root, name: "destination", isDirectory: true)
        let collision = try source("second.txt", in: destination).source.url
        try FileArchive.create([first.reference, second.reference], output: archive, format: .zip, password: "",
                               includeHidden: false, cancel: CancellationFlag())
        var stagedDirectory: URL?
        let center = OperationCenter { conflict in
            stagedDirectory = conflict.source.url.deletingLastPathComponent()
            return .cancel
        }
        center.enqueue(ArchiveTask(work: .extract, sources: [FileReference(archive)], password: ""),
                       target: FileReference(destination))
        let job = try XCTUnwrap(center.orderedJobs.first)
        try await waitUntil { !center.running }
        XCTAssertTrue(job.cancelled)
        XCTAssertEqual(job.completed, 1)
        XCTAssertEqual(job.waiting, 1)
        XCTAssertFalse(manager.fileExists(atPath: try XCTUnwrap(stagedDirectory).path))

        let alreadyPublished = destination.appendingPathComponent("first.txt")
        let firstIdentity = try FileIdentity(alreadyPublished)
        try manager.removeItem(at: collision)
        center.retry(job)
        try await waitUntil { !center.running }
        XCTAssertEqual(job.completed, 2)
        XCTAssertEqual(try FileIdentity(alreadyPublished), firstIdentity)
        XCTAssertEqual(try String(contentsOf: collision, encoding: .utf8), "second.txt")
        XCTAssertNil(job.staging)
    }

    @MainActor
    func testPauseWaitsForCurrentFileThenUsesPendingOrder() async throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let destination = try FileOperations.create(in: root, name: "destination", isDirectory: true)
        let center = OperationCenter()
        let first = try source("first", in: root)
        let second = try source("second", in: root)
        let pendingA = try source("pending-A", in: root)
        let pendingB = try source("pending-B", in: root)

        // Hold the file worker until the first item is in flight and the pause is requested.
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let holding = Task.detached {
            try await FileWorker.run {
                entered.signal()
                _ = gate.wait(timeout: .now() + 10)
            }
        }
        defer { gate.signal(); center.setPaused(false) }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)

        center.enqueue([first, second], target: destination, kind: .copy)
        let active = try XCTUnwrap(center.orderedJobs.first)
        try await waitUntil { active.currentItem == first.id }
        center.setPaused(true)
        center.enqueue([pendingA], target: destination, kind: .copy)
        center.enqueue([pendingB], target: destination, kind: .copy)
        let pending = try XCTUnwrap(center.orderedJobs.last)
        center.reorder(pending, offset: -1)
        XCTAssertEqual(center.orderedJobs.dropFirst().map { $0.items[0].source.name }, ["pending-B", "pending-A"])
        gate.signal()
        _ = try await holding.value
        try await waitUntil { center.atFileBoundary }
        XCTAssertEqual(active.completed, 1)
        XCTAssertTrue(manager.fileExists(atPath: destination.appendingPathComponent("first").path))
        XCTAssertFalse(manager.fileExists(atPath: destination.appendingPathComponent("second").path))
        XCTAssertFalse(manager.fileExists(atPath: destination.appendingPathComponent("pending-B").path))

        center.setPaused(false)
        try await waitUntil { !center.running }
        XCTAssertTrue(center.jobs.allSatisfy { $0.completed == $0.items.count })
        XCTAssertEqual(center.notice?.title, "已将 1 项复制到 destination")
        XCTAssertEqual(Set(try manager.contentsOfDirectory(atPath: destination.path)),
                       ["first", "second", "pending-A", "pending-B"])
    }

    @MainActor
    func testCancellingPausedFolderLeavesNoPublishedDirectory() async throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let folder = try FileOperations.create(in: root, name: "folder", isDirectory: true)
        _ = try source("first", in: folder)
        _ = try source("second", in: folder)
        let destination = try FileOperations.create(in: root, name: "destination", isDirectory: true)
        let center = OperationCenter()
        let item = TransferItem(reference: FileReference(folder))
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let holding = Task.detached {
            try await FileWorker.run(pausable: true) {
                entered.signal()
                _ = gate.wait(timeout: .now() + 10)
            }
        }
        defer { gate.signal(); center.setPaused(false) }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        center.enqueue([item], target: destination, kind: .copy)
        let job = try XCTUnwrap(center.orderedJobs.first)
        try await waitUntil { job.currentItem == item.id }
        center.setPaused(true)
        gate.signal()
        _ = try await holding.value
        try await waitUntil { center.atFileBoundary }
        XCTAssertEqual(job.completed, 0)
        XCTAssertFalse(manager.fileExists(atPath: destination.appendingPathComponent("folder").path))
        center.cancel(job)
        try await waitUntil { !center.running }
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: destination.path).isEmpty)
        XCTAssertEqual(job.completed, 0)
    }

    @MainActor
    func testRetryLeavesCompletedItemsAloneAndRechecksSource() async throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let destination = try FileOperations.create(in: root, name: "destination", isDirectory: true)
        let center = OperationCenter()
        let valid = try source("valid", in: root)
        let replaced = try source("replaced", in: root)
        center.setPaused(true)
        center.enqueue([valid, replaced], target: destination, kind: .copy)
        let job = try XCTUnwrap(center.orderedJobs.first)

        _ = try FileOperations.rename(replaced.source.url, name: "original")
        _ = try source("replaced", in: root)
        center.setPaused(false)
        try await waitUntil { !center.running }
        XCTAssertEqual(job.completed, 1)
        XCTAssertEqual(job.failed, 1)

        let firstCopy = try FileIdentity(destination.appendingPathComponent("valid"))
        center.retry(job)
        try await waitUntil { !center.running }
        XCTAssertEqual(job.completed, 1)
        XCTAssertEqual(job.failed, 1)
        XCTAssertEqual(try FileIdentity(destination.appendingPathComponent("valid")), firstCopy)
        XCTAssertFalse(manager.fileExists(atPath: destination.appendingPathComponent("replaced").path))
    }

    @MainActor
    func testEncryptedArchiveCanBeRetriedWithCorrectedPassword() async throws {
        let manager = FileManager.default
        let root = try FileOperations.create(in: manager.temporaryDirectory, name: UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let file = try source("document.txt", in: root)
        let archive = root.appendingPathComponent("protected.zip")
        let destination = try FileOperations.create(in: root, name: "destination", isDirectory: true)
        try FileArchive.create([file.reference], output: archive, format: .encryptedZIP, password: "archive test password",
                               includeHidden: false, cancel: CancellationFlag())

        let center = OperationCenter()
        center.enqueue(ArchiveTask(work: .extract, sources: [FileReference(archive)], password: "wrong"),
                       target: FileReference(destination))
        let job = try XCTUnwrap(center.orderedJobs.first)
        try await waitUntil { !center.running }
        XCTAssertEqual(job.failed, 1)
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: destination.path).isEmpty)

        center.retryArchive(job, password: "archive test password")
        try await waitUntil { !center.running }
        XCTAssertEqual(job.completed, 1)
        XCTAssertEqual(job.failed, 0)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("document.txt"), encoding: .utf8), "document.txt")
    }

    private func source(_ name: String, in directory: URL) throws -> TransferItem {
        let url = try FileOperations.create(in: directory, name: name, isDirectory: false)
        try Data(name.utf8).write(to: url)
        return TransferItem(reference: FileReference(url))
    }

    @MainActor
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let expiry = Date().addingTimeInterval(5)
        while !predicate() {
            if Date() >= expiry { throw FileProblem("Timed out waiting for queue state") }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}
