import AppKit
import Darwin
import FileCore
import XCTest
@testable import SugarBarn

final class DirectoryPerformanceTests: XCTestCase {
    func testEventRootUsesPathComponentsAndPreservesAlias() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("A", isDirectory: true)
        let alias = root.appendingPathComponent("Alias", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        let route = try XCTUnwrap(DirectoryEventRoot(alias))
        let missing = route.physical.appendingPathComponent("gone.txt")
        XCTAssertEqual(route.relativeComponents(of: missing.path), ["gone.txt"])
        XCTAssertEqual(route.displayedPath(missing.path)?.path, alias.appendingPathComponent("gone.txt").path)
        let neighbor = route.physical.deletingLastPathComponent().appendingPathComponent("AB/gone.txt")
        XCTAssertNil(route.relativeComponents(of: neighbor.path))
        XCTAssertEqual(route.relativeComponents(of: route.physical.path), [])
    }

    @MainActor
    func testRefreshScheduleUsesFixedWindowAndFlushesPendingPaths() {
        let start = ContinuousClock.now
        var now = start
        var batches: [(Int, DirectoryChange)] = []
        var allowed = true
        let schedule = DirectoryRefreshSchedule(clock: { now }, wait: { _ in try await Task.sleep(for: .seconds(30)) },
                                               ready: { allowed }) { change in
            batches.append((Int(start.duration(to: now).components.attoseconds / 1_000_000_000_000_000) +
                            Int(start.duration(to: now).components.seconds) * 1000, change))
        }
        for elapsed in stride(from: 0, through: 960, by: 40) {
            now = start + .milliseconds(elapsed)
            let url = URL(fileURLWithPath: "/batch/item-\(elapsed)")
            schedule.submit(DirectoryChange(paths: [url]))
        }
        XCTAssertEqual(batches.map { $0.0 }, [0, 200, 400, 600, 800])
        allowed = false
        var manual = DirectoryChange()
        manual.manual = true
        schedule.submit(manual)
        XCTAssertEqual(batches.count, 5)
        allowed = true
        schedule.drain()
        XCTAssertTrue(batches.last?.1.manual == true)
        XCTAssertEqual(batches.flatMap { $0.1.paths.keys }.count, 25)
        XCTAssertFalse(schedule.hasPending)
    }

    func testMergingRenameBatchesKeepsFinalDestination() {
        let a = URL(fileURLWithPath: "/queue/A")
        let b = URL(fileURLWithPath: "/queue/B")
        let c = URL(fileURLWithPath: "/queue/C")
        var first = DirectoryChange(paths: [a, b], renames: [a: b])
        first.merge(DirectoryChange(paths: [b, c], renames: [b: c]))
        XCTAssertEqual(first.renames, [a: c, b: c])
    }

    @MainActor
    func testEmptyFlushDoesNotDelayNextDirectoryChange() {
        var changes = 0
        let clock = ContinuousClock.now
        let schedule = DirectoryRefreshSchedule(clock: { clock }) { _ in changes += 1 }
        let directory = URL(fileURLWithPath: "/folder", isDirectory: true)
        var flush = DirectoryChange(immediate: true)
        flush.flush = [directory]
        schedule.submit(flush)
        XCTAssertEqual(changes, 0)
        schedule.submit(DirectoryChange(paths: [directory.appendingPathComponent("file")]))
        XCTAssertEqual(changes, 1)
    }

    @MainActor
    func testRemoteChangeRefreshesMatchingDirectoryAcrossMappingsOnOneConnection() throws {
        let connection = UUID()
        let directory = try RemotePath("/team/shared")
        let mappingA = RemoteMapping(name: "A", connectionID: connection, remoteRoot: try RemotePath("/team"))
        let mappingB = RemoteMapping(name: "B", connectionID: connection, remoteRoot: directory)
        let mappingC = RemoteMapping(name: "C", connectionID: UUID(), remoteRoot: directory)
        let library = Library.shared
        let original = library.remoteMappings
        library.remoteMappings += [mappingA, mappingB, mappingC]
        defer { library.remoteMappings = original }

        let panes = [mappingA, mappingB, mappingC].map {
            Pane(initial: .init(remote: RemoteLocation(mappingID: $0.id, path: directory)), showHidden: false)
        }
        let revisions = panes.map(\.remoteRevision)
        var change = DirectoryChange()
        change.remoteParentsByConnection[connection] = [directory]
        DirectoryChanges.shared.submit(change)
        XCTAssertEqual(panes.map(\.remoteRevision), [revisions[0] + 1, revisions[1] + 1, revisions[2]])
    }

    @MainActor
    func testConcurrentSubscribersShareOneReadAndCancellationIsIndependent() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = BlockingRead()
        let joined = expectation(description: "three subscribers")
        let store = DirectoryListingStore(didSubscribe: { if $0 == 3 { joined.fulfill() } }) {
            url, hidden, _, flag, preview in
            gate.enter()
            try flag.check()
            return try DirectoryReader.entries(in: url, showHidden: hidden, includeDetailMetadata: false, onBatch: preview)
        }
        let a = Task { try await store.fetch(root, hidden: false) }
        let b = Task { try await store.fetch(root, hidden: false) }
        let c = Task { try await store.fetch(root, hidden: false) }
        await fulfillment(of: [joined], timeout: 3)
        a.cancel()
        b.cancel()
        gate.release()
        let result = try await c.value
        XCTAssertTrue(result.entries.isEmpty)
        XCTAssertEqual(gate.count, 1)
        for task in [a, b] {
            do { _ = try await task.value; XCTFail("Cancelled subscriber returned a snapshot") }
            catch { XCTAssertTrue(error is CancellationError) }
        }
    }

    @MainActor
    func testChangeDuringReadIsReconciledBeforeFirstCompleteSnapshot() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let route = try XCTUnwrap(DirectoryEventRoot(root))
        let ready = expectation(description: "read completed enumeration")
        let gate = BlockingRead()
        let store = DirectoryListingStore(reader: { url, hidden, _, flag, preview in
            let result = try DirectoryReader.entries(in: url, showHidden: hidden, cancel: flag,
                                                     includeDetailMetadata: false, onBatch: preview)
            ready.fulfill()
            gate.enter()
            return result
        })
        let lease = store.watching(route)
        defer { withExtendedLifetime(lease) {} }
        let task = Task { try await store.fetch(root, hidden: false) }
        await fulfillment(of: [ready], timeout: 3)
        let appeared = route.physical.appendingPathComponent("appeared.txt")
        try Data().write(to: appeared)
        store.invalidate(DirectoryChange(paths: [appeared]))
        gate.release()
        let result = try await task.value
        XCTAssertEqual(result.entries.map(\.name), ["appeared.txt"])
        XCTAssertEqual(gate.count, 1)
    }

    @MainActor
    func testRetargetedAliasRejectsItsShareOfAnInFlightRead() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first", isDirectory: true)
        let second = root.appendingPathComponent("second", isDirectory: true)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        for (folder, name) in [(first, "old.txt"), (second, "new.txt")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data().write(to: folder.appendingPathComponent(name))
        }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
        let entered = expectation(description: "reader captured the old directory")
        let joined = expectation(description: "alias joined the read")
        let gate = BlockingRead()
        defer { gate.release() }
        let store = DirectoryListingStore(didSubscribe: { if $0 == 2 { joined.fulfill() } }, reader: {
            directory, hidden, _, flag, preview in
            let rows = try DirectoryReader.entries(in: directory, showHidden: hidden, cancel: flag,
                                                   includeDetailMetadata: false, onBatch: preview)
            if rows.first?.name == "old.txt" {
                entered.fulfill()
                gate.enter()
            }
            return rows
        })
        let direct = Task { try await store.fetch(first, hidden: false) }
        await fulfillment(of: [entered], timeout: 3)
        let throughAlias = Task { try await store.fetch(alias, hidden: false) }
        await fulfillment(of: [joined], timeout: 3)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second)
        gate.release()

        let unchanged = try await direct.value
        XCTAssertEqual(unchanged.entries.map(\.name), ["old.txt"])
        do {
            _ = try await throughAlias.value
            XCTFail("The old listing was displayed under a retargeted alias")
        } catch {
            XCTAssertTrue(error is FileProblem)
        }
        let current = try await store.fetch(alias, hidden: false)
        XCTAssertEqual(current.entries.map(\.id), [alias.appendingPathComponent("new.txt").path])
    }

    @MainActor
    func testAliasedDirectoryPatchDoesNotDuplicateDirectoryEntries() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target", isDirectory: true)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let route = try XCTUnwrap(DirectoryEventRoot(alias))
        let store = DirectoryListingStore()
        let lease = store.watching(route)
        defer { withExtendedLifetime(lease) {} }
        let before = try await store.fetch(alias, hidden: false)
        XCTAssertTrue(before.entries.isEmpty)
        let added = alias.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: added, withIntermediateDirectories: false)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [added]))
        let after = try await store.fetch(alias, hidden: false)
        XCTAssertEqual(after.entries.map(\.id), [added.path])
    }

    @MainActor
    func testCaseOnlyRenameWithOneNotificationReplacesOldSpellingAndKeepsSelection() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("ReadMe.txt")
        let destination = root.appendingPathComponent("README.txt")
        try Data().write(to: original)
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw XCTSkip("This test needs a case-insensitive volume")
        }
        let pane = Pane(location: LocationReference(root), showHidden: false)
        try await until { pane.rows.count == 1 && !pane.loading }
        pane.select(original)
        _ = try FileOperations.rename(original, name: destination.lastPathComponent)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [destination], immediate: true))
        try await until { pane.rows.map(\.id) == [destination.path] }
        XCTAssertEqual(pane.selection, [destination.path])
    }

    @MainActor
    func testVolumeRefreshDropsRowsFromReplacedDirectoryBeforeReadingItsReplacement() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("active", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let old = directory.appendingPathComponent("old.txt")
        try Data().write(to: old)
        let pane = Pane(location: LocationReference(directory), showHidden: false)
        try await until { pane.rows.map(\.id) == [old.path] && !pane.loading }
        pane.select(old)

        try FileManager.default.moveItem(at: directory, to: root.appendingPathComponent("previous"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let new = directory.appendingPathComponent("new.txt")
        try Data().write(to: new)
        pane.refreshVolumes()

        XCTAssertTrue(pane.rows.isEmpty)
        XCTAssertTrue(pane.selection.isEmpty)
        try await until { pane.rows.map(\.id) == [new.path] && !pane.loading }
    }

    @MainActor
    func testSuspendedOutlineDoesNotRestartForApplicationChanges() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = root.appendingPathComponent("item.txt")
        try Data().write(to: item)
        let gate = BlockingRead()
        gate.release()
        let outline = DirectoryOutline(reader: { directory, hidden, cancel in
            gate.enter()
            return try DirectoryReader.entries(in: directory, showHidden: hidden, cancel: cancel, includeDetailMetadata: false)
        })
        outline.setExpanded(root, expanded: true, showHidden: false)
        try await until { outline.children(of: root.path).count == 1 }
        let revision = outline.revision
        outline.suspend()
        DirectoryChanges.shared.submit(DirectoryChange(roots: [root], immediate: true))
        XCTAssertFalse(outline.isLoading(root.path))
        XCTAssertEqual(outline.revision, revision)
        outline.refresh(showHidden: false)
        try await until { gate.count >= 2 && outline.revision > revision + 1 }
        XCTAssertEqual(gate.count, 2)
    }

    @MainActor
    func testDisclosureTracksVisibleChildrenInFileAndFolderTrees() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file.txt")
        let hidden = root.appendingPathComponent(".folder", isDirectory: true)
        try Data().write(to: file)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: false)
        let files = DirectoryDisclosure()
        let folders = DirectoryDisclosure()
        files.observe(.init(url: root, showHidden: false))
        folders.observe(.init(url: root, showHidden: true, foldersOnly: true))
        try await until { files.canExpand && folders.canExpand }
        folders.observe(.init(url: root, showHidden: false, foldersOnly: true))
        try FileManager.default.removeItem(at: file)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [file]))
        try await until { !files.canExpand }
        XCTAssertFalse(folders.canExpand)
        let child = root.appendingPathComponent("Child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [child]))
        try await until { files.canExpand && folders.canExpand }
        try FileManager.default.removeItem(at: child)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [child]))
        try await until { !files.canExpand && !folders.canExpand }
    }

    @MainActor
    func testRenamingTabFolderUpdatesOpenTabsAndUndoRestoresTheirPaths() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Before", isDirectory: true)
        let nested = folder.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data().write(to: nested.appendingPathComponent("item.txt"))

        let library = Library.shared
        let workspace = library.workspace
        let recentFolders = library.recentFolders
        defer { library.workspace = workspace; library.recentFolders = recentFolders }
        let operations = OperationCenter()
        let browser = Browser(operations: operations)
        browser.openTab(LocationReference(folder))
        let sourceTab = browser.tab
        browser.openTab(at: .init(location: LocationReference(nested), browseRoot: LocationReference(folder)))
        let commands = browser.tabCommands(sourceTab).primary
        XCTAssertEqual(commands.prefix(3).map(\.title), ["复制名称", "复制路径", "重命名"])
        XCTAssertTrue(try XCTUnwrap(commands.first { $0.key == "rename" }).enabled)

        browser.rename(try FileEntry(folder), reference: FileReference(folder), to: "After", pane: sourceTab.left)
        let renamed = root.appendingPathComponent("After", isDirectory: true)
        let renamedNested = renamed.appendingPathComponent("Nested", isDirectory: true)
        try await until { sourceTab.label == "After" && browser.pane.directory?.path == renamedNested.path && !browser.pane.loading }
        XCTAssertEqual(browser.pane.rows.map(\.name), ["item.txt"])
        XCTAssertEqual(browser.pane.currentHistoryLocation.browseRoot?.url.path, renamed.path)
        XCTAssertFalse(sourceTab.left.canBack)

        operations.undo()
        try await until { sourceTab.label == "Before" && browser.pane.directory?.path == nested.path && !browser.pane.loading }
        XCTAssertEqual(browser.pane.rows.map(\.name), ["item.txt"])
    }

    @MainActor
    func testLocalChangesUpdateBothPanesAndNoChangeKeepsPresentation() async throws {
        let root = try makeDirectory()
        let other = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: other)
        }
        let a = root.appendingPathComponent("A.txt")
        try Data([1]).write(to: a)
        let left = Pane(location: LocationReference(root), showHidden: false)
        let right = Pane(location: LocationReference(root), showHidden: false)
        let unrelated = Pane(location: LocationReference(other), showHidden: false)
        try await until { !left.loading && !right.loading && !unrelated.loading }
        left.select(a)
        let revision = left.rowsRevision
        let unrelatedRevision = unrelated.listingRevision
        left.refreshContents()
        try await until { !left.loading }
        XCTAssertEqual(left.rowsRevision, revision)
        XCTAssertEqual(left.selection, [a.path])
        let b = root.appendingPathComponent("B.txt")
        try Data([2]).write(to: b)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [b], immediate: true))
        try await until { left.rows.count == 2 && right.rows.count == 2 }
        XCTAssertEqual(left.rows.map(\.name), right.rows.map(\.name))
        XCTAssertEqual(left.selection, [a.path])
        XCTAssertEqual(unrelated.listingRevision, unrelatedRevision)
        XCTAssertEqual(left.presentation.rowDifference?.inserted.count, 1)
    }

    @MainActor
    func testCacheSeparatesHiddenOptionsAndEvictsLeastRecentEntry() async throws {
        let root = try makeDirectory()
        let other = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: other)
        }
        let visible = root.appendingPathComponent("visible.txt")
        try Data().write(to: visible)
        try Data().write(to: root.appendingPathComponent(".secret"))
        let gate = BlockingRead()
        gate.release()
        let store = DirectoryListingStore(limits: .init(directories: 2, entries: 100, bytes: 100_000), reader: {
            url, hidden, _, flag, preview in
            gate.enter()
            return try DirectoryReader.entries(in: url, showHidden: hidden, cancel: flag,
                                               includeDetailMetadata: false, onBatch: preview)
        })
        let first = store.watching(try XCTUnwrap(DirectoryEventRoot(root)))
        let second = store.watching(try XCTUnwrap(DirectoryEventRoot(other)))
        defer { withExtendedLifetime((first, second)) {} }
        let ordinary = try await store.fetch(root, hidden: false)
        let hidden = try await store.fetch(root, hidden: true)
        XCTAssertEqual(ordinary.entries.map(\.name), [visible.lastPathComponent])
        XCTAssertEqual(Set(hidden.entries.map(\.name)), ["visible.txt", ".secret"])
        _ = try await store.fetch(root, hidden: false, scope: .folders)
        XCTAssertEqual(gate.count, 2)
        _ = try await store.fetch(other, hidden: false)
        _ = try await store.fetch(root, hidden: false)
        XCTAssertEqual(gate.count, 3)
        _ = try await store.fetch(root, hidden: true)
        XCTAssertEqual(gate.count, 4)
    }

    @MainActor
    func testFolderSizesInvalidateOnlyChangedAncestors() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A", isDirectory: true)
        let b = root.appendingPathComponent("B", isDirectory: true)
        let c = root.appendingPathComponent("C", isDirectory: true)
        for folder in [a, b, c] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data([1]).write(to: folder.appendingPathComponent("item.txt"))
        }
        let nested = a.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let cache = FolderSizeCache()
        for folder in [a, b, c] { _ = cache.value(for: folder, observer: self) { _ in } }
        try await until { cache.cachedSizes.count == 3 }
        let original = cache.cachedSizes
        let added = nested.appendingPathComponent("added.txt")
        try Data([2, 3]).write(to: added)
        cache.invalidate(paths: [added], roots: [])
        XCTAssertNil(cache.cachedSizes[a.path])
        XCTAssertEqual(cache.cachedSizes[b.path], original[b.path])
        XCTAssertEqual(cache.cachedSizes[c.path], original[c.path])
        try await until { cache.cachedSizes[a.path] == 3 }
        cache.removeObserver(self)
    }

    @MainActor
    func testPreviewContentVersionChangesForReplacedFileOnly() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a.jpg")
        let b = root.appendingPathComponent("b.jpg")
        try Data([1]).write(to: a)
        let pane = Pane(location: LocationReference(root), showHidden: false)
        try await until { pane.rows.count == 1 && !pane.loading }
        let entry = try XCTUnwrap(pane.rows.first)
        let initial = pane.contentVersion(for: entry)
        try Data([2]).write(to: b)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [b], immediate: true))
        try await until { pane.rows.count == 2 }
        XCTAssertEqual(pane.contentVersion(for: entry), initial)
        try Data([3]).write(to: a, options: .atomic)
        if let modified = initial.modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: a.path)
        }
        DirectoryChanges.shared.submit(DirectoryChange(paths: [a], immediate: true))
        try await until { pane.contentVersion(for: entry) != initial }
        XCTAssertGreaterThan(pane.contentVersion(for: entry).revision, initial.revision)
    }

    @MainActor
    func testExplicitContentChangeInvalidatesPreviewWithUnchangedIdentity() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("image.jpg")
        try Data([1]).write(to: url)
        let pane = Pane(location: LocationReference(root), showHidden: false)
        try await until { pane.rows.count == 1 && !pane.loading }
        let entry = try XCTUnwrap(pane.rows.first)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [url], effect: .content, immediate: true))
        try await until { pane.contentVersion(for: entry).revision > 0 }
        let before = pane.contentVersion(for: entry)
        let identity = try FileIdentity(url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data([2]))
        try handle.close()
        let modified = timespec(tv_sec: identity.modifiedSeconds, tv_nsec: identity.modifiedNanos)
        let times = [modified, modified]
        let result = url.withUnsafeFileSystemRepresentation { path in
            times.withUnsafeBufferPointer { utimensat(AT_FDCWD, path, $0.baseAddress, 0) }
        }
        XCTAssertEqual(result, 0)
        XCTAssertEqual(try FileIdentity(url), identity)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [url], effect: .content, immediate: true))
        try await until { pane.contentVersion(for: entry).revision > before.revision }
    }

    @MainActor
    func testURLTransferKeepsTheIdentityCapturedAtEnqueue() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("item.txt")
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try Data([1]).write(to: source)
        let operations = OperationCenter()
        let browser = Browser(operations: operations)
        browser.transfer([source], to: destination, kind: .copy)
        try Data([2]).write(to: source, options: .atomic)
        try await until { operations.jobs.count == 1 && !operations.running }
        XCTAssertEqual(operations.jobs.first?.failed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("item.txt").path))
    }

    @MainActor
    func testCloudMetadataFailureIsNotAConfirmedLocalFile() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("item.txt")
        try Data().write(to: url)
        let entry = try XCTUnwrap(DirectoryReader.entry(at: url, showHidden: false))
        let failed = CloudStatusCache { _ in throw FileProblem("读取失败") }
        let ordinary = CloudStatusCache { _ in nil }
        guard case .unavailable = await failed.lookup(for: entry) else {
            return XCTFail("A failed metadata lookup must not authorize thumbnail generation")
        }
        guard case .available(nil) = await ordinary.lookup(for: entry) else {
            return XCTFail("A successful lookup can establish that no cloud status is present")
        }
    }

    @MainActor
    func testCloudQueryReturnsVisibleStatusAndDropsCancelledSubscriber() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let urls = ["placeholder", "downloading", "downloaded", "offline"].map { root.appendingPathComponent($0) }
        for url in urls { try Data().write(to: url) }
        let files = try urls.map { try XCTUnwrap(DirectoryReader.entry(at: $0, showHidden: false)) }
        let gate = BlockingRead()
        let waiting = expectation(description: "offline query started")
        let cache = CloudStatusCache { url in
            switch url.lastPathComponent {
            case "placeholder": return .placeholder
            case "downloading": return .downloading
            case "downloaded": return .downloaded
            default:
                waiting.fulfill()
                gate.enter()
                return .downloaded
            }
        }
        let placeholder = await cache.status(for: files[0])
        let downloading = await cache.status(for: files[1])
        let downloaded = await cache.status(for: files[2])
        XCTAssertEqual([placeholder, downloading, downloaded], [.placeholder, .downloading, .downloaded])
        let task = Task { await cache.status(for: files[3]) }
        await fulfillment(of: [waiting], timeout: 3)
        task.cancel()
        let cancelled = await task.value
        XCTAssertNil(cancelled)
        gate.release()
    }

    @MainActor
    func testAppKitTableAndGridAcceptSmallChangesAndKeepSelectedFile() throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<40 { try Data().write(to: root.appendingPathComponent("item-\(index).txt")) }
        let initial = DirectorySort.name.order(try DirectoryReader.entries(in: root, showHidden: false, includeDetailMetadata: false),
                                               ascending: true)
        let selected = initial[20].id
        let addedURL = root.appendingPathComponent("a-new.txt")
        try Data().write(to: addedURL)
        let added = try XCTUnwrap(DirectoryReader.entry(at: addedURL, showHidden: false))
        let updated = [added] + initial
        let browser = Browser()
        let pane = browser.pane
        func picture(_ entries: [FileEntry]) -> Pane.RowPresentation {
            var result = Pane.RowPresentation()
            result.rows = entries
            result.indexes = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($0.element.id, $0.offset) })
            return result
        }
        let old = picture(initial)
        let next = picture(updated)
        let delta = try XCTUnwrap(Pane.RowDifference.between(old, next, changed: [added.id], from: 1, orderChanged: false))
        XCTAssertEqual(delta.inserted, IndexSet(integer: 0))
        func surface(_ picture: Pane.RowPresentation, _ version: Int, _ layout: FileListLayout) -> FileSurface {
            FileSurface(browser: browser, pane: pane, entries: picture.rows, selection: [selected], extensions: true,
                        checkboxes: true, search: false, sort: .name, ascending: true, visibleColumns: [.type, .size],
                        columnWidths: [:], grouping: .none, renameRequest: 0, focusRequest: 0, revealSelection: 0,
                        scrollRequest: 0, marked: [], rowsRevision: version, rowIndexes: picture.indexes,
                        rowDifference: version == 2 ? delta : nil, listLayout: layout)
        }
        for layout: FileListLayout in [.details, .list, .icons, .thumbnails] {
            let initial = surface(old, 1, layout)
            let coordinator = initial.makeCoordinator()
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
            if layout.usesGrid { coordinator.makeGrid(in: scroll) }
            else { coordinator.makeTable(in: scroll) }
            coordinator.attach(scroll)
            coordinator.apply(initial)
            scroll.layoutSubtreeIfNeeded()
            coordinator.apply(surface(next, 2, layout))
            scroll.layoutSubtreeIfNeeded()
            if let table = scroll.documentView as? NSTableView {
                XCTAssertEqual(table.numberOfRows, 41)
                XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 21))
            }
            if let grid = scroll.documentView as? NSCollectionView {
                XCTAssertEqual(grid.numberOfItems(inSection: 0), 41)
                XCTAssertEqual(grid.selectionIndexPaths, [IndexPath(item: 21, section: 0)])
            }
            coordinator.detach()
        }
    }

    @MainActor
    func testSingleClickOnSelectedNameRequestsInlineRenameAndDoubleClickCancelsIt() async throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("report.txt")
        try Data().write(to: file)
        let entry = try FileEntry(file)
        let browser = Browser()
        let pane = Pane(location: LocationReference(root), showHidden: false)
        try await until { pane.rows.contains(where: { $0.id == entry.id }) }
        pane.selection = [entry.id]
        let surface = FileSurface(browser: browser, pane: pane, entries: [entry], selection: [entry.id], extensions: true,
                                  checkboxes: false, search: false, sort: .name, ascending: true, visibleColumns: [],
                                  columnWidths: [:], grouping: .none, renameRequest: 0, focusRequest: 0, revealSelection: 0,
                                  scrollRequest: 0, marked: [], rowIndexes: [entry.id: 0])
        let coordinator = surface.makeCoordinator()
        let frame = NSRect(x: 0, y: 0, width: 600, height: 280)
        let window = RenameTestWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let scroll = NSScrollView(frame: frame)
        window.contentView = scroll
        coordinator.makeTable(in: scroll)
        coordinator.attach(scroll)
        defer { coordinator.detach() }
        coordinator.apply(surface)
        scroll.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(scroll.documentView as? FileTable)
        XCTAssertTrue(window.makeFirstResponder(table))
        let nameColumn = try XCTUnwrap(table.tableColumns.firstIndex { $0.identifier.rawValue == DetailColumn.name.rawValue })
        let cell = try XCTUnwrap(table.view(atColumn: nameColumn, row: 0, makeIfNecessary: true) as? NSTableCellView)
        cell.layoutSubtreeIfNeeded()
        let label = try XCTUnwrap(cell.textField)
        let point = label.convert(NSPoint(x: 4, y: label.bounds.midY), to: nil)

        func click(count: Int) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                            clickCount: count, pressure: 1))
        }

        coordinator.trackRenameClick(try click(count: 1), in: table, row: 0, label: label)
        coordinator.trackRenameClick(try click(count: 2), in: table, row: 0, label: label)
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.05))
        XCTAssertEqual(pane.renameRequest, 0)
        coordinator.trackRenameClick(try click(count: 1), in: table, row: 0, label: label)
        try await until { pane.renameRequest == 1 }
        XCTAssertEqual(pane.renameItem?.location.id, entry.id)
    }

    private final class RenameTestWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    @MainActor
    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "Directory work did not reach the expected state")
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private final class BlockingRead: @unchecked Sendable {
        private let condition = NSCondition()
        private var calls = 0
        private var released = false

        var count: Int {
            condition.lock()
            defer { condition.unlock() }
            return calls
        }

        func enter() {
            condition.lock()
            defer { condition.unlock() }
            calls += 1
            while !released { condition.wait() }
        }

        func release() {
            condition.lock()
            defer { condition.unlock() }
            released = true
            condition.broadcast()
        }
    }
}
