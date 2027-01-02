import AppKit
import CoreServices
import Darwin
import FileCore
import Observation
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

    func testInitialEventsKeepRealAdditionsRescansAndDirectoryReplacements() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let added = root.appendingPathComponent("child")
        let identity = try FileIdentity(root, follow: true)
        let flags = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir)
        let event = DirectoryEvent(path: root.path, flags: flags)
        let child = DirectoryEvent(path: added.path, flags: UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile))
        func changes(_ batch: [DirectoryEvent]) -> [DirectoryEvent] {
            DirectoryEvent.initialChanges(batch, root: root, identity: identity)
        }
        XCTAssertTrue(changes([event, child]).isEmpty)
        XCTAssertEqual(changes([child]).count, 1)
        XCTAssertEqual(DirectoryEvent.initialChanges([event], root: root, identity: nil).count, 1)
        let dropped = DirectoryEvent(path: root.path, flags: flags | UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        XCTAssertEqual(changes([dropped]).count, 1)
        try Data().write(to: added)
        XCTAssertEqual(changes([event, child]).map(\.path), [added.path])
        let moved = root.appendingPathExtension("old")
        try FileManager.default.moveItem(at: root, to: moved)
        defer { try? FileManager.default.removeItem(at: moved) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        XCTAssertEqual(changes([event, child]).count, 2)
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
            if gate.count == 0 { ready.fulfill() }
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
    func testBackgroundAliasReceivesEditsBeforeSystemNotification() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target", isDirectory: true)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let file = alias.appendingPathComponent("item.txt")
        try Data([1]).write(to: file)
        let store = DirectoryListingStore()
        var lease = store.watching(try XCTUnwrap(DirectoryEventRoot(alias)))
        let before = try await store.fetch(alias, hidden: false)
        withExtendedLifetime(lease) {}
        lease = nil
        await Task.yield()

        try Data([1, 2, 3]).write(to: file)
        store.invalidate(DirectoryChange(paths: [file], effect: .content, immediate: true))
        let after = try await store.fetch(alias, hidden: false)
        XCTAssertEqual(after.baseVersion, before.version)
        XCTAssertEqual(after.changedPaths, [file.path])
        XCTAssertEqual(after.entries.first?.size, 3)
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

        // A replacement at the same path can arrive as a change to the folder itself.
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [root]))
        try await until { files.canExpand && folders.canExpand }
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
        browser.pane.applySearch("item")
        try await until { !browser.pane.searching && browser.pane.rows.map(\.name) == ["item.txt"] }

        browser.rename(try FileEntry(folder), reference: FileReference(folder), to: "After", pane: sourceTab.left)
        let renamed = root.appendingPathComponent("After", isDirectory: true)
        let renamedNested = renamed.appendingPathComponent("Nested", isDirectory: true)
        try await until { sourceTab.label == "After" && browser.pane.directory?.path == renamedNested.path &&
            !browser.pane.loading && !browser.pane.searching }
        XCTAssertEqual(browser.pane.filter, "item")
        XCTAssertEqual(browser.pane.rows.map(\.name), ["item.txt"])
        let expected = renamedNested.appendingPathComponent("item.txt").resolvingSymlinksInPath()
        XCTAssertEqual(browser.pane.rows.first?.url.resolvingSymlinksInPath().path, expected.path)
        XCTAssertEqual(browser.pane.currentHistoryLocation.browseRoot?.url.path, renamed.path)
        XCTAssertFalse(sourceTab.left.canBack)

        operations.undo()
        try await until { sourceTab.label == "Before" && browser.pane.directory?.path == nested.path &&
            !browser.pane.loading && !browser.pane.searching }
        XCTAssertEqual(browser.pane.filter, "item")
        XCTAssertEqual(browser.pane.rows.map(\.name), ["item.txt"])
    }

    @MainActor
    func testNestedBatchRenameUsesFinalPathsForTabsAndSelection() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Parent", isDirectory: true)
        let child = folder.appendingPathComponent("Child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let file = child.appendingPathComponent("item.txt")
        try Data().write(to: file)
        let pane = Pane(location: LocationReference(child), showHidden: false)
        try await until { pane.rows.map(\.id) == [file.path] }
        pane.select(file)
        var rules = RenameRules()
        rules.prefix = "New"
        let rows = BatchRename.preview([folder, child].map { FileReference($0) }, rules: rules)
        let result = BatchRename.apply(rows)
        XCTAssertTrue(result.failures.isEmpty)
        let change = DirectoryChange(batchRename: result)
        let renamed = root.appendingPathComponent("NewParent/NewChild", isDirectory: true)
        XCTAssertEqual(change.renamedFolders[child]?.path, renamed.path)
        let moves = change.renamedFolders.sorted { $0.key.pathComponents.count > $1.key.pathComponents.count }
        XCTAssertTrue(pane.followRenamedFolders(moves))
        try await until { pane.selection == [renamed.appendingPathComponent("item.txt").path] }
        XCTAssertEqual(pane.directory?.path, renamed.path)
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
    func testCommandsIgnoreUnrelatedRowsAndResolveCurrentSelection() async throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A.txt")
        let b = root.appendingPathComponent("B.txt")
        try Data([1]).write(to: a)
        let browser = Browser()
        let tab = BrowserTab(initial: .init(location: LocationReference(root)), hidden: false)
        browser.tabs = [tab]
        browser.activeID = tab.id
        let pane = tab.left
        try await until { !pane.loading && pane.rowCount == 1 }
        pane.select(a)
        let rename = try XCTUnwrap(browser.toolbarCommands()["rename"])
        let updates = ReadCounter()
        withObservationTracking {
            _ = browser.toolbarCommands()
        } onChange: { updates.increment() }
        let menuUpdates = ReadCounter()
        withObservationTracking {
            _ = BrowserMenus().commands(for: browser)
        } onChange: { menuUpdates.increment() }

        pane.refreshContents()
        try await until { !pane.loading }
        try Data([2]).write(to: b)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [b], immediate: true))
        try await until { pane.rowCount == 2 }
        XCTAssertEqual(updates.value, 0)
        XCTAssertEqual(menuUpdates.value, 0)
        XCTAssertEqual(pane.selected.map(\.id), [a.path])

        let countUpdates = ReadCounter()
        withObservationTracking {
            _ = pane.rowCount
            _ = pane.selectionCount
        } onChange: { countUpdates.increment() }
        pane.select(b)
        XCTAssertEqual(updates.value, 1)
        XCTAssertEqual(menuUpdates.value, 1)
        XCTAssertEqual(countUpdates.value, 0)
        XCTAssertEqual(pane.selected.map(\.id), [b.path])
        rename.perform()
        XCTAssertEqual(pane.renameItem?.location.id, b.path)

        try Data([3, 4, 5]).write(to: b)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [b], effect: .content, immediate: true))
        try await until { pane.selected.first?.size == 3 }
        XCTAssertEqual(countUpdates.value, 0)
        try FileManager.default.removeItem(at: b)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [b], immediate: true))
        try await until { pane.rowCount == 1 && pane.selectionCount == 0 }
        XCTAssertTrue(pane.selected.isEmpty)
        XCTAssertEqual(countUpdates.value, 1)
        let previousRequest = pane.renameRequest
        rename.perform()
        XCTAssertEqual(pane.renameRequest, previousRequest)
        try FileManager.default.removeItem(at: a)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [a], immediate: true))
        try await until { !pane.hasRows }
        let selectAll = try XCTUnwrap(browser.toolbarCommands()["selectAll"])
        XCTAssertFalse(selectAll.enabled)
        try Data([4]).write(to: a)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [a], immediate: true))
        try await until { pane.hasRows }
        XCTAssertEqual(browser.toolbarCommands()["selectAll"]?.enabled, true)

        let right = Pane(location: LocationReference(root), showHidden: false)
        tab.right = right
        tab.split = true
        tab.onRight = true
        try await until { !right.loading && right.rowCount == 1 }
        selectAll.perform()
        XCTAssertEqual(right.selected.map(\.id), [a.path])
        XCTAssertTrue(pane.selection.isEmpty)
        rename.perform()
        XCTAssertEqual(right.renameItem?.location.id, a.path)
        XCTAssertEqual(pane.renameRequest, previousRequest)
    }

    @MainActor
    func testPatchedRowsRestoreImmediatelyAndRevalidateDuringReturn() async throws {
        let root = try makeDirectory()
        let other = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: other)
        }
        let file = root.appendingPathComponent("A.txt")
        let added = root.appendingPathComponent("B.txt")
        try Data([1]).write(to: file)
        let pane = Pane(location: LocationReference(root), showHidden: false)
        pane.setSort(.name, ascending: true)
        try await until { !pane.loading && pane.rows.count == 1 }
        try Data([2]).write(to: added)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [added], immediate: true))
        try await until { pane.rows.count == 2 }
        pane.navigate(LocationReference(other))
        try await until { !pane.loading && pane.rows.isEmpty }
        try Data([1, 2, 3]).write(to: file)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [file], effect: .content, immediate: true))
        let revision = pane.rowsRevision
        pane.navigate(LocationReference(root))
        XCTAssertEqual(pane.rows.map(\.id), [file.path, added.path])
        XCTAssertEqual(pane.rowsRevision, revision + 1)
        try await until { !pane.loading && pane.rows.first?.size == 3 }
        XCTAssertEqual(pane.rows.count, 2)
        XCTAssertEqual(pane.presentation.rowDifference?.updated, IndexSet(integer: 0))
    }

    @MainActor
    func testSelectionTracksPresentationOrderAndExternalBurst() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = (0..<32).map { root.appendingPathComponent("item-\($0).txt") }
        try Data().write(to: files[0])
        let pane = Pane(location: LocationReference(root), showHidden: false)
        pane.setSort(.name, ascending: true)
        try await until { !pane.loading && pane.rows.count == 1 }
        for file in files.dropFirst() { try Data().write(to: file) }
        for file in files.prefix(8) { try FileManager.default.removeItem(at: file) }
        try await until { Set(pane.rows.map(\.id)) == Set(files.dropFirst(8).map(\.path)) }
        pane.selection = Set(files.map(\.path))
        XCTAssertEqual(pane.selected, pane.rows)
        let ascending = pane.rows
        pane.setSort(.name, ascending: false)
        try await until { pane.rows == Array(ascending.reversed()) }
        XCTAssertEqual(pane.selected, pane.rows)
        XCTAssertEqual(pane.selectionCount, pane.selection.count)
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
    func testDirectoryCacheKeepsAShortBackgroundWatchAfterLastConsumer() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("item.txt"))
        let reads = ReadCounter()
        let store = DirectoryListingStore(reader: {
            url, hidden, _, _, _ in
            reads.increment()
            return try DirectoryReader.entries(in: url, showHidden: hidden, includeDetailMetadata: false)
        }, backgroundWatchGrace: .seconds(2))
        var lease: DirectoryChanges.Subscription? = store.watching(try XCTUnwrap(DirectoryEventRoot(root)))
        _ = try await store.fetch(root, hidden: false)
        XCTAssertEqual(reads.value, 1)

        withExtendedLifetime(lease) {}
        lease = nil
        try await Task.sleep(for: .milliseconds(100))
        _ = try await store.fetch(root, hidden: false)
        XCTAssertEqual(reads.value, 1)

        try Data("changed".utf8).write(to: root.appendingPathComponent("item.txt"))
        let physicalRoot = try XCTUnwrap(DirectoryEventRoot(root)).physical
        DirectoryChanges.shared.submit(DirectoryChange(roots: [physicalRoot]))
        try await Task.sleep(for: .milliseconds(100))
        _ = try await store.fetch(root, hidden: false)
        XCTAssertEqual(reads.value, 2)
    }

    @MainActor
    func testDirectoryCacheReconcilesSmallChangesWithoutASecondScan() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.txt")
        let second = root.appendingPathComponent("second.txt")
        try Data().write(to: first)
        let reads = ReadCounter()
        let store = DirectoryListingStore(reader: {
            url, hidden, _, _, _ in
            reads.increment()
            return try DirectoryReader.entries(in: url, showHidden: hidden, includeDetailMetadata: false)
        })
        let lease = store.watching(try XCTUnwrap(DirectoryEventRoot(root)))
        _ = try await store.fetch(root, hidden: false)
        try Data().write(to: second)
        let physicalRoot = try XCTUnwrap(DirectoryEventRoot(root)).physical
        store.invalidate(DirectoryChange(paths: [physicalRoot.appendingPathComponent("second.txt")]))
        let snapshot = try await store.fetch(root, hidden: false)
        defer { withExtendedLifetime(lease) {} }
        XCTAssertEqual(reads.value, 1)
        XCTAssertEqual(Set(snapshot.entries.map(\.name)), ["first.txt", "second.txt"])
        XCTAssertEqual(snapshot.changedPaths, [second.path])
        try FileManager.default.removeItem(at: first)
        store.invalidate(DirectoryChange(paths: [physicalRoot.appendingPathComponent("first.txt")]))
        let removed = try await store.fetch(root, hidden: false)
        XCTAssertEqual(removed.baseVersion, snapshot.version)
        XCTAssertEqual(removed.entries.map(\.name), ["second.txt"])
        XCTAssertEqual(removed.changedPaths, [first.path])
        XCTAssertEqual(reads.value, 1)
    }

    @MainActor
    func testCleanCacheChecksDirectoryTimestampBeforeEventsArrive() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DirectoryListingStore()
        let lease = store.watching(try XCTUnwrap(DirectoryEventRoot(root)))
        defer { withExtendedLifetime(lease) {} }
        let before = try await store.fetch(root, hidden: false)
        let child = root.appendingPathComponent("new.txt")
        try Data().write(to: child)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: root.path)
        let added = try await store.fetch(root, hidden: false)
        XCTAssertNotEqual(added.version, before.version)
        XCTAssertEqual(added.entries.map(\.name), ["new.txt"])
        try FileManager.default.removeItem(at: child)
        let removed = try await store.fetch(root, hidden: false)
        XCTAssertTrue(removed.entries.isEmpty)
    }

    @MainActor
    func testOldListingIsRevalidatedEvenWhenTheDirectoryTimestampDoesNotChange() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("item.txt")
        try Data([1]).write(to: child)
        let store = DirectoryListingStore(cacheLifetime: .zero)
        let lease = store.watching(try XCTUnwrap(DirectoryEventRoot(root)))
        defer { withExtendedLifetime(lease) {} }
        let before = try await store.fetch(root, hidden: false)
        try Data([1, 2, 3]).write(to: child)
        var preview: UUID?
        let result = try await store.fetch(root, hidden: false, onCached: { preview = $0.version })
        XCTAssertEqual(preview, before.version)
        XCTAssertNotEqual(result.version, before.version)
        XCTAssertEqual(result.entries.first?.size, 3)
    }

    @MainActor
    func testBackgroundWatchReconcilesExternalFileEdits() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file.txt")
        try Data([1]).write(to: file)
        let store = DirectoryListingStore()
        var lease: DirectoryChanges.Subscription? = store.watching(try XCTUnwrap(DirectoryEventRoot(root)))
        var result = try await store.fetch(root, hidden: false)
        withExtendedLifetime(lease) {}
        lease = nil
        try await Task.sleep(for: .milliseconds(100))
        try Data([2, 3, 4]).write(to: file)
        let deadline = ContinuousClock.now + .seconds(5)
        while result.entries.first?.size != 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            result = try await store.fetch(root, hidden: false)
        }
        XCTAssertEqual(result.entries.first?.size, 3)
        // The mutation can be delivered with a root event, which requires a full scan.
        XCTAssertEqual(result.entries.first?.id, file.path)
    }

    @MainActor
    func testWatcherEvictionDiscardsPresentationAndForcesRevalidation() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DirectoryListingStore(backgroundWatchLimit: 0)
        let route = try XCTUnwrap(DirectoryEventRoot(root))
        var lease = store.watching(route)
        let snapshot = try await store.fetch(root, hidden: false)
        var discarded = false
        XCTAssertTrue(store.trackPresentation(version: snapshot.version) { discarded = true })
        withExtendedLifetime(lease) {}
        lease = nil
        try await until { discarded }
        let next = store.watching(route)
        defer { withExtendedLifetime(next) {} }
        let refreshed = try await store.fetch(root, hidden: false)
        XCTAssertNotEqual(snapshot.version, refreshed.version)
    }

    @MainActor
    func testRapidReturnReceivesPendingEditFromBackgroundWatch() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("same-name.txt")
        try Data([1]).write(to: file)
        let pane = Pane(location: LocationReference(root), showHidden: false)
        try await until { !pane.loading && pane.rows.first(where: { $0.id == file.path })?.size == 1 }
        pane.navigate(LocationReference(other))
        try await until { !pane.loading }
        try Data([1, 2, 3]).write(to: file)
        pane.navigate(LocationReference(root))
        try await until { !pane.loading && pane.rows.first(where: { $0.id == file.path })?.size == 3 }
    }

    @MainActor
    func testRenderedListingsRespectSortAndPressureAcrossSeveralDirectories() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = (0..<6).map { root.appendingPathComponent(String($0), isDirectory: true) }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for name in ["a", "b"] { try Data().write(to: folder.appendingPathComponent(name)) }
        }
        let pane = Pane(location: LocationReference(folders[0]), showHidden: false)
        pane.setSort(.name, ascending: true)
        try await until { !pane.loading && pane.rows.count == 2 }
        for folder in folders.dropFirst() {
            pane.navigate(LocationReference(folder))
            try await until { !pane.loading && pane.rows.count == 2 }
        }
        pane.navigate(LocationReference(folders[0]))
        XCTAssertEqual(pane.rows.map(\.name), ["a", "b"])
        try await until { !pane.loading }
        pane.setSort(.name, ascending: false)
        pane.navigate(LocationReference(folders[1]))
        try await until { !pane.loading }
        XCTAssertEqual(pane.rows.map(\.name), ["b", "a"])
        DirectoryListingStore.shared.discardUnused()
        pane.navigate(LocationReference(folders[0]))
        XCTAssertTrue(pane.rows.isEmpty)
        try await until { !pane.loading }
        XCTAssertEqual(pane.rows.map(\.name), ["b", "a"])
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
            if let table = scroll.documentView as? NSTableView {
                let y = table.rect(ofRow: 12).minY + 4
                scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                XCTAssertEqual(scroll.contentView.bounds.minY, y, accuracy: 0.5)
            }
            coordinator.apply(surface(next, 2, layout))
            scroll.layoutSubtreeIfNeeded()
            if let table = scroll.documentView as? NSTableView {
                XCTAssertEqual(table.numberOfRows, 41)
                XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 21))
                XCTAssertEqual(scroll.contentView.bounds.minY, table.rect(ofRow: 13).minY + 4, accuracy: 0.5)
                XCTAssertEqual(table.tableColumn(withIdentifier: .init("check"))?.headerToolTip, "选择可见项目 · 1/41")
            }
            if let grid = scroll.documentView as? NSCollectionView {
                XCTAssertEqual(grid.numberOfItems(inSection: 0), 41)
                XCTAssertEqual(grid.selectionIndexPaths, [IndexPath(item: 21, section: 0)])
            }
            coordinator.detach()
        }
    }

    @MainActor
    func testLargeThumbnailRequestsStayWithinOriginalConcurrencyLimit() {
        XCTAssertEqual(FileSurface.Coordinator.thumbnailLimit(side: 50, scale: 2), 8)
        XCTAssertEqual(FileSurface.Coordinator.thumbnailLimit(side: 100, scale: 2), 8)
        XCTAssertEqual(FileSurface.Coordinator.thumbnailLimit(side: 200, scale: 2), 4)
        XCTAssertEqual(FileSurface.Coordinator.thumbnailLimit(side: 300, scale: 1), 4)
    }

    @MainActor
    func testDirectoryAvailabilityIsStableAcrossFolderChanges() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let subdirectory = root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: false)
        let pane = Pane(initial: .init(location: LocationReference(root)), showHidden: false, observing: false)
        XCTAssertTrue(pane.hasDirectory)
        let changes = ReadCounter()
        withObservationTracking {
            _ = pane.showsDualBrowse
            _ = pane.minimumListWidth
        } onChange: { changes.increment() }
        pane.navigate(LocationReference(subdirectory))
        XCTAssertEqual(changes.value, 0)
        XCTAssertEqual(pane.directory?.path, subdirectory.path)
        pane.navigate(nil)
        XCTAssertFalse(pane.hasDirectory)
        XCTAssertEqual(changes.value, 1)
    }

    @MainActor
    func testTabRebindingDoesNotShareRowRevisionsSelectionOrPendingRows() throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = Browser()
        let left = Pane(location: nil, showHidden: false)
        let right = Pane(location: nil, showHidden: false)
        func surface(_ pane: Pane, _ label: String, _ selected: Int) throws -> FileSurface {
            let entries = try (0..<3).map { i in
                let url = root.appendingPathComponent("\(label)\(i).txt")
                try Data().write(to: url)
                return try FileEntry(url)
            }
            return FileSurface(browser: browser, pane: pane, entries: entries, selection: [entries[selected].id],
                               extensions: true, checkboxes: true, search: false, sort: .name, ascending: true,
                               visibleColumns: [.size], columnWidths: [.name: 230], grouping: .none, renameRequest: 0,
                               focusRequest: 1, revealSelection: 0, scrollRequest: 1, marked: [], rowsRevision: 1,
                               rowIndexes: Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($1.id, $0) }))
        }
        var a = try surface(left, "A", 0)
        var b = try surface(right, "B", 1)
        // A delta for another pane can have a matching base revision but different unchanged rows.
        b.rowDifference = Pane.RowDifference(fromRevision: 1, removed: [], inserted: [], updated: [1])
        for layout in FileListLayout.allCases {
            a.listLayout = layout
            b.listLayout = layout
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 670, height: 350))
            let coordinator = a.makeCoordinator()
            if layout.usesGrid { coordinator.makeGrid(in: scroll) }
            else { coordinator.makeTable(in: scroll) }
            coordinator.attach(scroll)
            defer { coordinator.detach() }
            for next in [a, b, a] {
                coordinator.apply(next)
                scroll.layoutSubtreeIfNeeded()
                let selected = next.pane === left ? 0 : 1
                if let table = scroll.documentView as? FileTable {
                    XCTAssertEqual(table.selectedRow, selected)
                    let column = table.column(withIdentifier: .init("name"))
                    let check = table.column(withIdentifier: .init("check"))
                    for row in next.entries.indices {
                        let cell = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView)
                        XCTAssertEqual(cell.textField?.toolTip, next.entries[row].id)
                        let box = try XCTUnwrap(table.view(atColumn: check, row: row, makeIfNecessary: true) as? NSButton)
                        XCTAssertEqual(box.state, selected == row ? .on : .off)
                    }
                } else {
                    let grid = try XCTUnwrap(scroll.documentView as? FileGrid)
                    XCTAssertEqual(grid.selectionIndexPaths, [IndexPath(item: selected, section: 0)])
                    XCTAssertEqual(grid.visibleItems().count, next.entries.count)
                    for case let item as IconItem in grid.visibleItems() {
                        let index = try XCTUnwrap(grid.indexPath(for: item))
                        XCTAssertEqual(item.reference, next.entries[index.item].id)
                    }
                }
            }
            let waiting = FileSurface(browser: browser, pane: right, entries: [], selection: [], extensions: true,
                                      checkboxes: true, search: false, sort: .name, ascending: true,
                                      visibleColumns: [.size], columnWidths: [:], grouping: .none, renameRequest: 0,
                                      focusRequest: 1, revealSelection: 0, scrollRequest: 1, marked: [],
                                      listLayout: layout, awaitingRows: true)
            coordinator.apply(waiting)
            XCTAssertTrue(scroll.isHidden)
            // Back out before the other tab has any rows. The old revision is
            // unchanged, but its cancelled cell work must be configured again.
            var returning = a
            returning.rowDifference = Pane.RowDifference(fromRevision: 1, removed: [], inserted: [], updated: [])
            coordinator.apply(returning)
            scroll.layoutSubtreeIfNeeded()
            XCTAssertFalse(scroll.isHidden)
            if let grid = scroll.documentView as? FileGrid {
                XCTAssertEqual(grid.selectionIndexPaths, [IndexPath(item: 0, section: 0)])
                XCTAssertEqual(grid.visibleItems().count, a.entries.count)
                for case let item as IconItem in grid.visibleItems() {
                    XCTAssertEqual(item.cloudTask?.isCancelled, false)
                }
            }
            coordinator.apply(waiting)
            left.setObserving(false)
            coordinator.apply(a)
            XCTAssertTrue(scroll.isHidden)
            coordinator.apply(b)
            XCTAssertFalse(scroll.isHidden)
            left.setObserving(true)
        }
    }

    @MainActor
    func testTabSwitchDuringGridBatchHidesOldItemsAndAppliesLatestPane() async throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let entries = try ["a", "b", "c"].map { name in
            let url = root.appendingPathComponent(name)
            try Data().write(to: url)
            return try FileEntry(url)
        }
        let browser = Browser()
        let first = Pane(location: nil, showHidden: false)
        let last = Pane(location: nil, showHidden: false)
        func surface(_ pane: Pane, _ files: [FileEntry]) -> FileSurface {
            FileSurface(browser: browser, pane: pane, entries: files, selection: [files[0].id], extensions: true,
                        checkboxes: false, search: false, sort: .name, ascending: true, visibleColumns: [],
                        columnWidths: [:], grouping: .none, renameRequest: 0, focusRequest: 0, revealSelection: 0,
                        scrollRequest: 0, marked: [], rowsRevision: files.count,
                        rowIndexes: Dictionary(uniqueKeysWithValues: files.enumerated().map { ($1.id, $0) }), listLayout: .icons)
        }
        let original = surface(first, [entries[0]])
        let coordinator = original.makeCoordinator()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        coordinator.makeGrid(in: scroll)
        coordinator.attach(scroll)
        defer { coordinator.detach() }
        coordinator.apply(original)
        scroll.layoutSubtreeIfNeeded()
        let grid = try XCTUnwrap(scroll.documentView as? FileGrid)
        var inserting = surface(first, [entries[0], entries[1]])
        inserting.rowDifference = Pane.RowDifference(fromRevision: 1, removed: [], inserted: [1], updated: [])
        coordinator.apply(inserting)
        first.renameItem = FileReference(entries[0].url)
        first.renameRequest += 1
        first.setObserving(false)
        coordinator.apply(surface(last, [entries[1]]))
        coordinator.apply(surface(last, [entries[2]]))
        XCTAssertTrue(scroll.isHidden)
        try await until { !scroll.isHidden && grid.numberOfItems(inSection: 0) == 1 }
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual((grid.item(at: IndexPath(item: 0, section: 0)) as? IconItem)?.reference, entries[2].id)
        XCTAssertNil(first.renameItem, "A later grid batch must not reopen a cancelled rename")
    }

    @MainActor
    func testTabSwitchEndsInlineRenameOnOriginalFileBeforeReusingCell() async throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.txt")
        let other = root.appendingPathComponent("other.txt")
        let renamed = root.appendingPathComponent("renamed.txt")
        try Data([1]).write(to: original)
        try Data([2]).write(to: other)
        let browser = Browser(operations: OperationCenter())
        let first = BrowserTab(nil, hidden: false)
        let second = BrowserTab(nil, hidden: false)
        browser.tabs = [first, second]
        browser.activeID = first.id
        browser.updateTabActivity()
        func surface(_ pane: Pane, _ url: URL) throws -> FileSurface {
            let entry = try FileEntry(url)
            return FileSurface(browser: browser, pane: pane, entries: [entry], selection: [entry.id], extensions: true,
                               checkboxes: false, search: false, sort: .name, ascending: true, visibleColumns: [],
                               columnWidths: [:], grouping: .none, renameRequest: pane.renameRequest, focusRequest: 0,
                               revealSelection: 0, scrollRequest: 0, marked: [], rowIndexes: [entry.id: 0])
        }
        let initial = try surface(first.left, original)
        let coordinator = initial.makeCoordinator()
        let frame = NSRect(x: 0, y: 0, width: 600, height: 280)
        let window = RenameTestWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let scroll = NSScrollView(frame: frame)
        window.contentView = scroll
        coordinator.makeTable(in: scroll)
        coordinator.attach(scroll)
        defer { coordinator.detach() }
        coordinator.apply(initial)
        scroll.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(scroll.documentView as? FileTable)
        let column = table.column(withIdentifier: .init("name"))
        let cell = try XCTUnwrap(table.view(atColumn: column, row: 0, makeIfNecessary: true) as? NSTableCellView)
        first.left.renameItem = FileReference(original)
        first.left.renameRequest += 1
        coordinator.apply(try surface(first.left, original))
        try await until { cell.textField?.currentEditor() != nil }
        try XCTUnwrap(cell.textField?.currentEditor()).string = renamed.lastPathComponent
        browser.activeID = second.id
        browser.updateTabActivity()
        coordinator.apply(try surface(second.left, other))
        XCTAssertNil(cell.textField?.currentEditor())
        XCTAssertEqual(cell.textField?.stringValue, other.lastPathComponent)
        try await until { FileManager.default.fileExists(atPath: renamed.path) }
        XCTAssertEqual(try Data(contentsOf: renamed), Data([1]))
        XCTAssertEqual(try Data(contentsOf: other), Data([2]))
    }

    @MainActor
    func testRapidTabSwitchRestoresOffsetAndColumnWidthOnlyForFinalPane() async throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let entries = try (0..<48).map { i in
            let url = root.appendingPathComponent("\(i).txt")
            try Data().write(to: url)
            return try FileEntry(url)
        }
        let indexes = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($1.id, $0) })
        let browser = Browser()
        let a = Pane(location: nil, showHidden: false)
        let b = Pane(location: nil, showHidden: false)
        func surface(_ pane: Pane, width: CGFloat) -> FileSurface {
            FileSurface(browser: browser, pane: pane, entries: entries, selection: [entries[0].id], extensions: true,
                        checkboxes: false, search: false, sort: .name, ascending: true,
                        visibleColumns: [.modified], columnWidths: [.name: width], grouping: .none,
                        renameRequest: 0, focusRequest: 0, revealSelection: 0, scrollRequest: 0, marked: [],
                        rowsRevision: 1, rowIndexes: indexes)
        }
        let first = surface(a, width: 260)
        let second = surface(b, width: 340)
        let coordinator = first.makeCoordinator()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 650, height: 230))
        coordinator.makeTable(in: scroll)
        coordinator.attach(scroll)
        defer { coordinator.detach() }
        let table = try XCTUnwrap(scroll.documentView as? FileTable)
        let column = try XCTUnwrap(table.tableColumn(withIdentifier: .init("name")))
        coordinator.apply(first)
        scroll.layoutSubtreeIfNeeded()
        a.offsets[a.surfaceLayout] = CGPoint(x: 0, y: 140)
        b.offsets[b.surfaceLayout] = CGPoint(x: 0, y: 420)
        coordinator.apply(second)
        coordinator.apply(first)
        await Task.yield()
        try await until { scroll.contentView.bounds.minY == 140 }
        XCTAssertEqual(column.width, 260)
        XCTAssertEqual(b.offsets[b.surfaceLayout]?.y, 420)
        coordinator.apply(second)
        try await until { scroll.contentView.bounds.minY == 420 }
        XCTAssertEqual(column.width, 340)
        XCTAssertEqual(a.offsets[a.surfaceLayout]?.y, 140)
    }

    @MainActor
    func testSharedBrowseTreeRestoresEachPaneExpansionWithoutReloadingTheRoot() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("branch", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let first = Pane(location: nil, showHidden: false)
        let second = Pane(location: nil, showHidden: false)
        let tree = FolderTreeState()
        tree.bind(first, root: root, hidden: false)
        try await until { tree.outline.children(of: root.path).count == 1 }
        let version = try XCTUnwrap(tree.outline.listings[root.path]?.version)
        tree.outline.setExpanded(child, expanded: true, showHidden: false)
        tree.pendingReveal = child.path
        tree.bind(second, root: root, hidden: false)
        XCTAssertNil(tree.pendingReveal)
        XCTAssertFalse(tree.outline.isExpanded(child.path))
        tree.bind(first, root: root, hidden: false)
        XCTAssertTrue(tree.outline.isExpanded(child.path))
        XCTAssertEqual(tree.outline.listings[root.path]?.version, version)
        let added = root.appendingPathComponent("added", isDirectory: true)
        try FileManager.default.createDirectory(at: added, withIntermediateDirectories: false)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [added]))
        try await until { tree.outline.children(of: root.path).count == 2 }
        tree.outline.setExpanded(root, expanded: false, showHidden: false)
        tree.bind(second, root: root, hidden: false)
        XCTAssertTrue(tree.outline.isExpanded(root.path))
        tree.bind(first, root: root, hidden: false)
        XCTAssertFalse(tree.outline.isExpanded(root.path))
        tree.bind(second, root: root, hidden: false)
        tree.bind(first, root: root, hidden: false, showsRoot: false)
        XCTAssertTrue(tree.outline.isExpanded(root.path))
    }

    @MainActor
    func testBrowseTreeOrderChangeDoesNotStrandPendingRefresh() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("a", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let outline = DirectoryOutline(foldersOnly: true)
        outline.setExpanded(root, expanded: true, showHidden: false)
        try await until { outline.children(of: root.path).count == 1 }

        // Queue a refresh behind the sort, then change tabs before either
        // background result can return to the main actor.
        outline.setOrder(DirectoryTreeOrder(ascending: false))
        let added = root.appendingPathComponent("b", isDirectory: true)
        try FileManager.default.createDirectory(at: added, withIntermediateDirectories: false)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [added], immediate: true))
        outline.setOrder(DirectoryTreeOrder())
        try await until { outline.children(of: root.path).map(\.name) == ["a", "b"] }
    }

    @MainActor
    func testUncachedNavigationHidesOldRowsAndHandlesEmptyAndNonemptyDestinations() throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let entries = try ["first.png", "other.png"].map { name in
            let url = root.appendingPathComponent(name)
            try Data().write(to: url)
            return try FileEntry(url)
        }
        let browser = Browser()
        for layout in FileListLayout.allCases {
            func surface(_ entry: FileEntry?, _ request: Int, loading: Bool = false) -> FileSurface {
                FileSurface(browser: browser, pane: browser.pane, entries: entry.map { [$0] } ?? [],
                            selection: entry.map { [$0.id] } ?? [], extensions: true, checkboxes: true,
                            search: false, sort: .name, ascending: true, visibleColumns: [.name], columnWidths: [:],
                            grouping: .none, renameRequest: 0, focusRequest: 0, revealSelection: 0,
                            scrollRequest: request, marked: [], rowsRevision: request,
                            rowIndexes: entry.map { [$0.id: 0] } ?? [:], listLayout: layout, awaitingRows: loading)
            }
            let initial = surface(entries[0], 1)
            let coordinator = initial.makeCoordinator()
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 570, height: 320))
            if layout.usesGrid { coordinator.makeGrid(in: scroll) }
            else { coordinator.makeTable(in: scroll) }
            coordinator.attach(scroll)
            defer { coordinator.detach() }
            coordinator.apply(initial)
            scroll.layoutSubtreeIfNeeded()
            for version in [2, 3] {
                coordinator.apply(surface(nil, version, loading: true))
                XCTAssertTrue(scroll.isHidden)
            }
            coordinator.apply(surface(entries[1], 3))
            scroll.layoutSubtreeIfNeeded()
            XCTAssertFalse(scroll.isHidden)
            if let table = scroll.documentView as? FileTable {
                XCTAssertEqual(table.selectedRow, 0)
                let column = table.column(withIdentifier: .init("name"))
                let cell = try XCTUnwrap(table.view(atColumn: column, row: 0, makeIfNecessary: true) as? NSTableCellView)
                XCTAssertEqual(cell.textField?.stringValue, entries[1].name)
            } else {
                let grid = try XCTUnwrap(scroll.documentView as? FileGrid)
                XCTAssertEqual(grid.selectionIndexPaths, [IndexPath(item: 0, section: 0)])
            }
            coordinator.apply(surface(nil, 4, loading: true))
            XCTAssertTrue(scroll.isHidden)
            coordinator.apply(surface(nil, 4))
            scroll.layoutSubtreeIfNeeded()
            XCTAssertFalse(scroll.isHidden)
            if let table = scroll.documentView as? FileTable { XCTAssertEqual(table.numberOfRows, 0) }
            if let grid = scroll.documentView as? FileGrid { XCTAssertEqual(grid.numberOfItems(inSection: 0), 0) }
        }
    }

    @MainActor
    func testConfiguredToolbarDoesNotObserveSelectAllAndPreservesGroupAndMenuCommands() async throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = Browser()
        let tab = BrowserTab(initial: .init(location: LocationReference(root)), hidden: false)
        browser.tabs = [tab]
        browser.activeID = tab.id
        try await until { !tab.left.loading }
        let layout = ToolbarLayout.productDefault
        let reference = browser.toolbarCommands()
        let configured = browser.toolbarCommands(for: layout)
        XCTAssertEqual(Set(configured.keys), layout.commandIDs)
        XCTAssertNotNil(configured["text"])
        XCTAssertNil(configured["selectAll"])
        for id in layout.commandIDs {
            XCTAssertEqual(configured[id]?.enabled, reference[id]?.enabled, id)
            XCTAssertEqual(configured[id]?.title, reference[id]?.title, id)
        }
        let changes = ReadCounter()
        withObservationTracking {
            _ = browser.toolbarCommands(for: layout)
        } onChange: { changes.increment() }
        let file = root.appendingPathComponent("new.txt")
        try Data([1]).write(to: file)
        DirectoryChanges.shared.submit(DirectoryChange(paths: [file], immediate: true))
        try await until { tab.left.hasRows }
        XCTAssertEqual(changes.value, 0)
        XCTAssertEqual(browser.toolbarCommands()["selectAll"]?.enabled, true)
        tab.left.select(file)
        XCTAssertEqual(changes.value, 1)
    }

    @MainActor
    func testTableDirectoryReplacementKeepsNamesSelectionAndCheckmarksInSync() throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        func files(_ prefix: String, _ count: Int) throws -> [FileEntry] {
            try (0..<count).map { index in
                let url = root.appendingPathComponent("\(prefix)-\(index).txt")
                try Data([UInt8(index)]).write(to: url)
                return try FileEntry(url)
            }
        }
        let first = try files("a", 34)
        let second = try files("z", 6)
        let browser = Browser()
        for layout: FileListLayout in [.details, .slideshow] {
            func surface(_ entries: [FileEntry], _ revision: Int, _ selected: Int) -> FileSurface {
                let indexes = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($0.element.id, $0.offset) })
                return FileSurface(browser: browser, pane: browser.pane, entries: entries, selection: [entries[selected].id],
                                   extensions: true, checkboxes: true, search: false, sort: .name, ascending: true,
                                   visibleColumns: [.size], columnWidths: [:], grouping: .none,
                                   renameRequest: 0, focusRequest: 0, revealSelection: 0, scrollRequest: revision,
                                   marked: [], rowsRevision: revision, rowIndexes: indexes, listLayout: layout)
            }
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 310))
            let coordinator = surface(first, 1, 1).makeCoordinator()
            coordinator.makeTable(in: scroll)
            coordinator.attach(scroll)
            defer { coordinator.detach() }
            let table = try XCTUnwrap(scroll.documentView as? FileTable)
            let name = table.column(withIdentifier: .init("name"))
            let check = table.column(withIdentifier: .init("check"))
            for (i, entries) in [first, second, first, Array(first.reversed())].enumerated() {
                coordinator.apply(surface(entries, i + 1, i))
                scroll.layoutSubtreeIfNeeded()
                XCTAssertEqual(table.numberOfRows, entries.count)
                XCTAssertEqual(table.selectedRow, i)
                for row in 0..<min(entries.count, 10) {
                    let field = try XCTUnwrap(table.view(atColumn: name, row: row, makeIfNecessary: true) as? NSTableCellView)
                    XCTAssertEqual(field.textField?.stringValue, entries[row].name)
                    XCTAssertEqual(field.textField?.toolTip, entries[row].id)
                    let button = try XCTUnwrap(table.view(atColumn: check, row: row, makeIfNecessary: true) as? NSButton)
                    XCTAssertEqual(button.state, row == i ? .on : .off)
                }
            }
        }
    }

    @MainActor
    func testGridItemsLayoutOptionalControlsAndUpdateSelection() throws {
        _ = NSApplication.shared
        for item in [CompactListItem(), IconItem()] {
            let view = item.view
            item.name.stringValue = "long name with spaces and 中文字符.png"
            view.frame = NSRect(x: 0, y: 0, width: item.compact ? 218 : 128, height: item.compact ? 26 : 144)
            item.setIconSize(100)
            item.setCheckboxVisible(false)
            view.layoutSubtreeIfNeeded()
            XCTAssertNil(item.check)
            let origin = item.icon.frame.minX
            item.setLocation("source · 下载中")
            item.setCheckboxVisible(true)
            item.isSelected = true
            view.layoutSubtreeIfNeeded()
            let checkbox = try XCTUnwrap(item.check)
            XCTAssertEqual(checkbox.state, .on)
            XCTAssertTrue(view.bounds.contains(item.name.frame))
            XCTAssertFalse(item.icon.frame.intersects(item.name.frame))
            if item.compact {
                XCTAssertGreaterThan(item.icon.frame.minX, origin)
                XCTAssertFalse(checkbox.frame.intersects(item.icon.frame))
            } else {
                XCTAssertEqual(item.icon.frame.width, 100)
                let location = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextField }.first { $0 !== item.name })
                XCTAssertFalse(location.isHidden)
                XCTAssertFalse(location.frame.intersects(item.name.frame))
                XCTAssertTrue(view.bounds.contains(location.frame))
                item.setLocation("")
                XCTAssertTrue(location.isHidden)
            }
            item.setCheckboxVisible(false)
            item.isSelected = false
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(item.icon.frame.minX, origin)
            XCTAssertTrue(checkbox.isHidden)
            XCTAssertEqual(checkbox.state, .off)
        }
    }

    @MainActor
    func testCloudQueueCancelsOnlyTheDepartingSubscriber() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = try (0..<6).map { i in
            let url = root.appendingPathComponent("file-\(i)")
            try Data().write(to: url)
            return try FileEntry(url)
        }
        let gate = BlockingRead()
        defer { gate.release() }
        let cache = CloudStatusCache { _ in gate.enter(); return .downloaded }
        let first = files.prefix(4).map { entry in Task { await cache.status(for: entry) } }
        try await until { gate.count == 4 }
        let removed = Task { await cache.status(for: files[4]) }
        let dropped = Task { await cache.status(for: files[5]) }
        let retained = Task { await cache.status(for: files[5]) }
        await Task.yield()
        removed.cancel()
        dropped.cancel()
        let cancelled = await [removed.value, dropped.value]
        XCTAssertTrue(cancelled.allSatisfy { $0 == nil })
        gate.release()
        for task in first { _ = await task.value }
        let result = await retained.value
        XCTAssertEqual(result, .downloaded)
        XCTAssertEqual(gate.count, 5)
    }

    @MainActor
    func testRenameShortcutTargetsSelectedFileWithTabMenuAvailable() async throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("selected.txt")
        try Data().write(to: file)
        let browser = Browser()
        let settings = browser.library.settings
        defer { browser.library.settings = settings }
        browser.library.settings.keys = .mac
        browser.library.settings.shortcuts = nil
        let tab = BrowserTab(initial: .init(location: LocationReference(root)), hidden: false)
        browser.tabs = [tab]
        browser.activeID = tab.id
        try await until { tab.left.rows.map(\.id) == [file.path] }
        tab.left.select(file)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                                  isARepeat: false, keyCode: 36))
        XCTAssertTrue(browser.performShortcut(event, responder: FileTable()))
        XCTAssertEqual(tab.left.renameItem?.location.id, file.path)
    }

    @MainActor
    func testCollapsingDuringReadCancelsLoadingFeedbackAndLateResult() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let entry = try FileEntry(child)
        let gate = BlockingRead()
        defer { gate.release() }
        let outline = DirectoryOutline(foldersOnly: true) { _, _, _ in
            gate.enter()
            return [entry]
        }
        var changes: [String?] = []
        outline.didChange = { changes.append($0) }
        outline.setExpanded(root, expanded: true, showHidden: false)
        XCTAssertTrue(outline.isExpanded(root.path))
        XCTAssertTrue(outline.isLoading(root.path))
        XCTAssertTrue(changes.isEmpty)
        try await until { gate.count == 1 && !changes.isEmpty }
        XCTAssertTrue(outline.isLoading(root.path))
        outline.setExpanded(root, expanded: false, showHidden: false)
        XCTAssertFalse(outline.isExpanded(root.path))
        XCTAssertFalse(outline.isLoading(root.path))
        let collapsed = outline.revision
        gate.release()
        try await Task.sleep(for: .milliseconds(110))
        XCTAssertEqual(outline.revision, collapsed)
        XCTAssertTrue(outline.children(of: root.path).isEmpty)
        outline.setExpanded(root, expanded: true, showHidden: false)
        try await until { outline.children(of: root.path).count == 1 }
        XCTAssertEqual(outline.children(of: root.path).first?.id, child.path)
        outline.setExpanded(root, expanded: false, showHidden: false)
        outline.setExpanded(root, expanded: true, showHidden: false)
        XCTAssertEqual(outline.children(of: root.path).first?.id, child.path)
        XCTAssertEqual(gate.count, 2)
    }

    @MainActor
    func testFileTreeExpansionKeepsVisibleCellsAndSelectionOnTheirFiles() async throws {
        try await checkFileTreeExpansion(childCount: 3)
        try await checkFileTreeExpansion(childCount: 36)
    }

    @MainActor
    private func checkFileTreeExpansion(childCount: Int) async throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("A", isDirectory: true)
        let sibling = root.appendingPathComponent("B.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([9]).write(to: sibling)
        for index in 0..<childCount { try Data([1, 2]).write(to: folder.appendingPathComponent("child-\(index).txt")) }
        let browser = Browser()
        let pane = Pane(location: LocationReference(root), showHidden: false)
        pane.viewMode = .directoryTree
        pane.setSort(.name, ascending: true)
        try await until { !pane.loading && pane.rows.count == 2 }
        pane.select(sibling)
        let parent = try XCTUnwrap(pane.rows.first)
        func surface() -> FileSurface {
            FileSurface(browser: browser, pane: pane, entries: pane.rows, selection: pane.selection,
                        extensions: true, checkboxes: true, search: false, sort: .name, ascending: true,
                        visibleColumns: [.type, .size], columnWidths: [:], grouping: .none,
                        renameRequest: 0, focusRequest: 0, revealSelection: 0, scrollRequest: 0, marked: [],
                        rowsRevision: pane.rowsRevision, rowIndexes: pane.presentation.indexes,
                        treeRows: pane.presentation.treeRows, treeUpdate: pane.presentation.treeUpdate)
        }
        let coordinator = surface().makeCoordinator()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 620, height: 310))
        coordinator.makeTable(in: scroll)
        coordinator.attach(scroll)
        defer { coordinator.detach() }
        coordinator.apply(surface())
        scroll.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(scroll.documentView as? FileTable)
        let name = table.column(withIdentifier: .init("name"))
        let check = table.column(withIdentifier: .init("check"))
        for expanded in [true, false, true, false] {
            pane.setTreeExpanded(parent, expanded: expanded)
            XCTAssertEqual(pane.isTreeExpanded(parent), expanded)
            try await until { pane.rows.count == (expanded ? childCount + 2 : 2) }
            coordinator.apply(surface())
            scroll.layoutSubtreeIfNeeded()
            XCTAssertEqual(table.numberOfRows, pane.rows.count)
            XCTAssertEqual(table.selectedRow, expanded ? childCount + 1 : 1)
            XCTAssertEqual(pane.selected.map(\.id), [sibling.path])
            let range = table.rows(in: table.visibleRect)
            for index in range.location..<NSMaxRange(range) {
                let view = try XCTUnwrap(table.view(atColumn: name, row: index, makeIfNecessary: true) as? NSTableCellView)
                XCTAssertEqual(view.textField?.stringValue, pane.rows[index].name)
                XCTAssertEqual(view.textField?.toolTip, pane.rows[index].id)
                let checkbox = try XCTUnwrap(table.view(atColumn: check, row: index, makeIfNecessary: true) as? NSButton)
                XCTAssertEqual(checkbox.state, pane.rows[index].id == sibling.path ? .on : .off)
            }
        }
    }

    @MainActor
    func testFolderTreeCellsFollowPathWhenRowsAreReused() async throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A", isDirectory: true)
        let inner = a.appendingPathComponent("inner", isDirectory: true)
        let b = root.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false)
        let browser = Browser()
        let tree = FolderTreeState()
        let frame = NSRect(x: 0, y: 0, width: 250, height: 280)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let scroll = NSScrollView(frame: frame)
        window.contentView = scroll
        let table = FolderTreeTable.Table()
        scroll.documentView = table
        func apply(_ urls: [URL], _ revision: Int) {
            let rows = urls.map { FolderTree.Row(folder: .init(url: $0), depth: $0 == inner ? 1 : 0, kind: .folder) }
            let source = FolderTreeTable(browser: browser, pane: browser.pane, tree: tree, rows: rows,
                                         revision: revision, selectedPath: b.path, revealPath: b.path, showsRoot: false,
                                         hidden: false, icons: .system, iconRevision: 0)
            table.apply(source, theme: .standard, light: true)
            scroll.layoutSubtreeIfNeeded()
        }
        func cell(_ index: Int) throws -> FolderTreeTable.Cell {
            try XCTUnwrap(table.view(atColumn: 0, row: index, makeIfNecessary: true) as? FolderTreeTable.Cell)
        }
        apply([a, b], 0)
        let first = try cell(0)
        let arrow = try XCTUnwrap(first.subviews.compactMap { $0 as? NSButton }.first)
        try await until { !arrow.isHidden }
        arrow.performClick(nil)
        try await until { tree.outline.children(of: a.path).count == 1 }
        apply([a, inner, b], 1)
        XCTAssertEqual(table.selectedRow, 2)
        XCTAssertEqual(try cell(1).textField?.stringValue, "inner")
        XCTAssertEqual((table.tableView(table, pasteboardWriterForRow: 1) as? NSURL)?.path, inner.path)
        try cell(0).expand(false)
        XCTAssertFalse(tree.outline.isExpanded(a.path))
        apply([a, b], 2)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertEqual(try cell(1).textField?.stringValue, "B")
        XCTAssertEqual((table.tableView(table, pasteboardWriterForRow: 1) as? NSURL)?.path, b.path)
        apply([b, a], 3)
        XCTAssertEqual(table.selectedRow, 0)
        XCTAssertTrue(try cell(0).subviews.compactMap { $0 as? NSButton }.allSatisfy(\.isHidden))
        XCTAssertEqual(try cell(1).textField?.stringValue, "A")
        let visibleArrow = try XCTUnwrap(cell(1).subviews.compactMap { $0 as? NSButton }.first)
        try await until { !visibleArrow.isHidden }
        visibleArrow.performClick(nil)
        XCTAssertTrue(tree.outline.isExpanded(a.path))
        XCTAssertFalse(tree.outline.isExpanded(b.path))

        // Keyboard focus can differ from the directory open in the right pane.
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        apply([a, inner, b], 4)
        XCTAssertEqual(table.selectedRow, 0)
        XCTAssertTrue(try cell(0).focused)
        XCTAssertTrue(try cell(0).expanded)
        XCTAssertFalse(try cell(2).focused)
        let left = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                 timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                 characters: "\u{f702}", charactersIgnoringModifiers: "\u{f702}",
                                                 isARepeat: false, keyCode: 123))
        table.keyDown(with: left)
        XCTAssertFalse(tree.outline.isExpanded(a.path))
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(try cell(0).focused)
    }

    @MainActor
    func testFolderTreeReplacesLoadingAndErrorRowsAndRevealsLargeBranch() throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = Browser()
        let tree = FolderTreeState()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 250, height: 280))
        let table = FolderTreeTable.Table()
        scroll.documentView = table
        let parent = FolderTree.Row(folder: .init(url: root), depth: 0, kind: .hiddenRoot)
        func apply(_ rows: [FolderTree.Row], revision: Int, reveal: String? = nil, pane: Pane? = nil) {
            let source = FolderTreeTable(browser: browser, pane: pane ?? browser.pane, tree: tree, rows: [parent] + rows,
                                         revision: revision, selectedPath: reveal, revealPath: reveal, showsRoot: false,
                                         hidden: false, icons: .system, iconRevision: 0)
            table.apply(source, theme: .standard, light: true)
            scroll.layoutSubtreeIfNeeded()
        }
        func view(_ row: Int) -> NSView? {
            table.view(atColumn: 0, row: row, makeIfNecessary: true)
        }
        apply([.init(folder: parent.folder, depth: 0, kind: .loading)], revision: 1)
        XCTAssertEqual((view(0) as? FolderTreeTable.Cell)?.textField?.stringValue, "..")
        XCTAssertNil(table.tableView(table, pasteboardWriterForRow: 0))
        XCTAssertTrue(view(1) is NSProgressIndicator)
        apply([.init(folder: parent.folder, depth: 0, kind: .error("denied"))], revision: 2)
        XCTAssertEqual((view(1) as? NSButton)?.toolTip, "denied")
        let children = (0..<520).map { index in
            let url = root.appendingPathComponent("folder-\(index)", isDirectory: true)
            return FolderTree.Row(folder: .init(url: url), depth: 0, kind: .folder)
        }
        apply([children[0]], revision: 3)
        XCTAssertEqual((view(1) as? FolderTreeTable.Cell)?.textField?.stringValue, "folder-0")
        let next = Pane(location: nil, showHidden: false)
        let path = children[519].folder.url.path
        // Switching tabs delivers the target before the expanded rows.
        apply([children[0]], revision: 3, reveal: path, pane: next)
        apply(children, revision: 4, reveal: path, pane: next)
        XCTAssertEqual(table.numberOfRows, 521)
        XCTAssertEqual(table.selectedRow, 520)
        XCTAssertTrue(table.rows(in: table.visibleRect).contains(520))
        XCTAssertEqual((view(520) as? FolderTreeTable.Cell)?.textField?.stringValue, "folder-519")
        apply([], revision: 5)
        XCTAssertEqual(table.numberOfRows, 1)
        XCTAssertEqual(table.selectedRow, -1)
    }

    @MainActor
    func testNameColumnOnlyShowsTreeAndGroupControlsWhenNeeded() async throws {
        _ = NSApplication.shared
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("child.txt"))
        let folder = try FileEntry(root)
        let browser = Browser()
        func surface(_ revision: Int, tree: Bool = false, grouping: FileGrouping = .none) -> FileSurface {
            FileSurface(browser: browser, pane: browser.pane, entries: [folder], selection: [], extensions: true,
                        checkboxes: false, search: false, sort: .name, ascending: true, visibleColumns: [],
                        columnWidths: [:], grouping: grouping, renameRequest: 0, focusRequest: 0, revealSelection: 0,
                        scrollRequest: 0, marked: [], rowsRevision: revision, rowIndexes: [folder.id: 0],
                        treeRows: tree ? [folder.id: Pane.TreeRow(depth: 0, expanded: false)] : nil)
        }
        let frame = NSRect(x: 0, y: 0, width: 600, height: 280)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let scroll = NSScrollView(frame: frame)
        window.contentView = scroll
        let coordinator = surface(1).makeCoordinator()
        coordinator.makeTable(in: scroll)
        coordinator.attach(scroll)
        defer { coordinator.detach() }
        let table = try XCTUnwrap(scroll.documentView as? FileTable)
        func cell(_ source: FileSurface) throws -> NSTableCellView {
            coordinator.apply(source)
            scroll.layoutSubtreeIfNeeded()
            let column = try XCTUnwrap(table.tableColumns.firstIndex { $0.identifier.rawValue == DetailColumn.name.rawValue })
            return try XCTUnwrap(table.view(atColumn: column, row: 0, makeIfNecessary: true) as? NSTableCellView)
        }
        let plain = try cell(surface(1))
        XCTAssertTrue(plain.subviews.compactMap { $0 as? NSButton }.isEmpty)
        XCTAssertEqual(plain.subviews.compactMap { $0 as? NSTextField }.count, 1)
        let tree = try cell(surface(2, tree: true))
        let disclosure = try XCTUnwrap(tree.subviews.compactMap { $0 as? NSButton }.first)
        try await until { !disclosure.isHidden }
        let grouped = try cell(surface(3, grouping: .type))
        XCTAssertFalse(grouped.subviews.contains { $0 is NSButton && !$0.isHidden })
        XCTAssertTrue(grouped.subviews.contains { ($0 as? NSTextField)?.stringValue == folder.type && !$0.isHidden })
        let restored = try cell(surface(4))
        XCTAssertFalse(restored.subviews.contains { $0 is NSButton && !$0.isHidden })
        XCTAssertEqual(restored.subviews.filter { $0 is NSTextField && !$0.isHidden }.count, 1)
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
        let tab = BrowserTab(initial: .init(location: LocationReference(root)), hidden: false)
        browser.tabs = [tab]
        browser.activeID = tab.id
        let pane = tab.left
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
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent("original.txt"))
        try Data().write(to: file)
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

    private final class ReadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0

        var value: Int { lock.withLock { calls } }
        func increment() { lock.withLock { calls += 1 } }
    }
}
