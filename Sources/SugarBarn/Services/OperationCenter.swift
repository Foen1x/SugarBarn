import AppKit
import FileCore
import Observation

enum FileWorker {
    private static let queue = DispatchQueue(label: "com.sugarbarn.file-operations", qos: .userInitiated)
    private static let transferQueue = DispatchQueue(label: "com.sugarbarn.file-transfers", qos: .userInitiated)

    static func run<T: Sendable>(pausable: Bool = false, _ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            (pausable ? transferQueue : queue).async { continuation.resume(with: Result { try operation() }) }
        }
    }
}

final class TransferProgress<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: Value?
    private var lastPublished: ContinuousClock.Instant?

    func record(_ value: Value) -> Bool {
        lock.withLock {
            latest = value
            let now = ContinuousClock.now
            if let lastPublished, lastPublished.duration(to: now) < .milliseconds(150) { return false }
            lastPublished = now
            return true
        }
    }

    var value: Value? { lock.withLock { latest } }
}

private final class CopyPauseGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var paused = false

    func setPaused(_ value: Bool) {
        condition.lock()
        paused = value
        condition.broadcast()
        condition.unlock()
    }

    func wake() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

    func wait(cancel: CancellationFlag, atBoundary: (Bool) -> Void) {
        condition.lock()
        defer { condition.unlock() }
        guard paused, !cancel.isCancelled else { return }
        atBoundary(true)
        while paused && !cancel.isCancelled { condition.wait() }
        atBoundary(false)
    }
}

struct StackItem: Identifiable {
    let id = UUID()
    let reference: FileReference
    var reason: String?
    var location: LocationReference { reference.location }
}

struct TransferItem: Identifiable {
    enum State: String {
        case waiting = "未处理", copying = "进行中", completed = "完成", skipped = "已跳过", failed = "失败"
    }

    let id = UUID()
    var reference: FileReference
    var stackID: UUID?
    var comparisonPath: String?
    var archiveSource: LocationReference?
    var source: LocationReference { archiveSource ?? reference.location }
    var displayName: String { archiveSource == nil ? source.name : reference.location.name }
    var state = State.waiting
    var message: String?
    var destination: URL?
}

@MainActor
@Observable
final class TransferJob: Identifiable {
    let id = UUID()
    let kind: TransferKind
    let targetReference: FileReference
    let keepsBothOnConflict: Bool
    let update: DirectoryUpdatePlan?
    var archive: ArchiveTask?
    @ObservationIgnored var archiveIdentity: FileIdentity?
    let archiveTitle: String?
    @ObservationIgnored var staging: ArchiveStaging?
    var title: String { archiveTitle ?? (update == nil ? kind.title : "单向更新") }
    var target: LocationReference { targetReference.location }
    var items: [TransferItem]
    var running = false
    var scheduled = true
    var cancelled = false
    var discarded = false
    var bytes: Int64 = 0
    var itemSize: Int64 = 0
    var currentItem: UUID?
    var flag = CancellationFlag()
    var completed: Int { items.filter { $0.state == .completed }.count }
    var skipped: Int { items.filter { $0.state == .skipped }.count }
    var failed: Int { items.filter { $0.state == .failed }.count }
    var waiting: Int { items.filter { $0.state == .waiting }.count }
    var canDiscardPreparation: Bool { !running && !scheduled && !discarded && archiveTitle != nil && (staging != nil || archive != nil) }
    var needsArchivePreparation: Bool { archive != nil && staging == nil }
    var eligibleForRetry: Bool { !discarded && !running && !scheduled && items.contains { $0.state == .failed || $0.state == .waiting } }
    var summary: String {
        "\(completed) 完成 · \(skipped) 跳过 · \(failed) 失败 · \(waiting) 未处理"
    }

    init(kind: TransferKind, target: FileReference, items: [TransferItem], update: DirectoryUpdatePlan? = nil,
         archive: ArchiveTask? = nil, keepsBothOnConflict: Bool = false) {
        self.kind = kind
        targetReference = target
        self.items = items
        self.update = update
        self.keepsBothOnConflict = keepsBothOnConflict
        self.archive = archive
        archiveTitle = archive?.title
    }
}

struct OperationNotice {
    let title: String
    var location: URL?
}

struct UndoAction {
    let id = UUID()
    let title: String
    var records: [UndoRecord]
}

@MainActor
@Observable
final class OperationCenter {
    static let shared = OperationCenter()
    private(set) var jobs: [TransferJob] = []
    private(set) var stack: [StackItem] = []
    var notice: OperationNotice?
    var undoAction: UndoAction?
    var undoing = false
    var running: Bool { jobs.contains { $0.running || $0.scheduled } }
    private(set) var pauseRequested = false
    private let copyPauseGate = CopyPauseGate()
    private(set) var atFileBoundary = false
    @ObservationIgnored private var boundaryWaiter: CheckedContinuation<Void, Never>?
    private var processing = false
    private let conflictChoice: ((TransferConflict) -> ConflictChoice)?

    var orderedJobs: [TransferJob] {
        jobs.filter(\.running) + jobs.reversed().filter(\.scheduled) + jobs.filter { !$0.running && !$0.scheduled }
    }

    var queueStatus: String {
        if pauseRequested { return processing && !atFileBoundary ? "当前文件结束后暂停" : "队列已暂停" }
        let count = jobs.filter(\.scheduled).count
        return count == 0 ? "传输队列" : "\(count) 个批次等待执行"
    }

    init(conflictChoice: ((TransferConflict) -> ConflictChoice)? = nil) {
        self.conflictChoice = conflictChoice
    }

    func activeTransfers(on volume: VolumeReference) -> [TransferJob] {
        func matches(_ other: VolumeReference?) -> Bool {
            if let uuid = volume.uuid { return other?.uuid == uuid }
            return other == volume
        }
        return jobs.filter { job in
            (job.running || job.scheduled) && (matches(job.target.volume) ||
                job.archive?.sources.contains { matches($0.location.volume) } == true ||
                job.items.contains { ($0.state == .waiting || $0.state == .copying) && matches($0.source.volume) })
        }
    }

    func activeTransfers(at root: URL) -> [TransferJob] {
        jobs.filter { job in
            (job.running || job.scheduled) && locations(for: job).contains { url in
                RemoteMounts.contains(url, in: root)
            }
        }
    }

    private func locations(for job: TransferJob) -> [URL] {
        [job.target.url] + (job.archive?.sources.map(\.location.url) ?? []) +
        job.items.filter { $0.state == .waiting || $0.state == .copying || $0.state == .failed }.map(\.source.url)
    }

    private func accepts(_ job: TransferJob) -> Bool {
        guard !locations(for: job).contains(where: RemoteMounts.shared.isReleasing) else {
            showError("系统卷正在推出", "请重新连接或选择其他目录。")
            return false
        }
        if RemoteMounts.shared.isUnverifiedMountDestination(job.target.url) {
            showError("目标系统卷不可用", "请重新挂载或选择其他目录。")
            return false
        }
        return true
    }

    func addToStack(_ urls: [URL]) {
        addToStack(references: urls.map { FileReference($0) })
    }

    func addToStack(references: [FileReference]) {
        var known = Set(stack.map(\.location.id))
        let added = references.filter { known.insert($0.location.id).inserted }.map { StackItem(reference: $0) }
        stack.append(contentsOf: added)
        notice = OperationNotice(title: added.isEmpty ? "所选项目已在暂存区" : "已加入 \(added.count) 项 · 查看暂存区")
    }

    func removeFromStack(_ id: UUID) { stack.removeAll { $0.id == id } }
    func clearStack() { stack.removeAll() }

    func relocateStackItem(_ id: UUID, to url: URL) {
        guard let index = stack.firstIndex(where: { $0.id == id }) else { return }
        if stack.contains(where: { $0.location.id == url.path && $0.id != id }) {
            stack.remove(at: index)
        } else {
            stack[index] = StackItem(reference: FileReference(url))
        }
    }

    func enqueue(_ items: [TransferItem], target: URL, kind: TransferKind) {
        enqueue(items, target: FileReference(target, follow: true), kind: kind)
    }

    func enqueue(_ items: [TransferItem], target: FileReference, kind: TransferKind, keepsBothOnConflict: Bool = false) {
        guard !items.isEmpty else { return }
        let job = TransferJob(kind: kind, target: target, items: items, keepsBothOnConflict: keepsBothOnConflict)
        schedule(job)
    }

    func enqueue(_ plan: DirectoryUpdatePlan) {
        guard !plan.paths.isEmpty else { return }
        let source = plan.source.location.availableURL ?? plan.source.location.url
        let items = plan.paths.map { path in
            TransferItem(reference: FileReference(source.appendingPathComponent(path)), comparisonPath: path)
        }
        let job = TransferJob(kind: .copy, target: plan.target, items: items, update: plan)
        schedule(job)
    }

    func enqueue(_ archive: ArchiveTask, target: FileReference) {
        guard let first = archive.sources.first else { return }
        let job = TransferJob(kind: .copy, target: target, items: [TransferItem(reference: first)], archive: archive)
        schedule(job)
    }

    private func schedule(_ job: TransferJob) {
        guard accepts(job) else { return }
        jobs.insert(job, at: 0)
        startNext()
    }

    func cancel(_ job: TransferJob) {
        job.flag.cancel()
        job.cancelled = true
        if job.running {
            copyPauseGate.wake()
            releaseBoundary()
        } else {
            job.scheduled = false
            job.staging = nil
            markCancelledItems(job)
        }
    }

    func discardPreparation(_ job: TransferJob) {
        guard job.canDiscardPreparation else { return }
        job.discarded = true
        job.archive = nil
        job.staging = nil
    }

    func setPaused(_ paused: Bool) {
        pauseRequested = paused
        copyPauseGate.setPaused(paused)
        if !paused {
            releaseBoundary()
            startNext()
        }
    }

    func canReorder(_ job: TransferJob, offset: Int) -> Bool {
        pendingSwap(job, offset: offset) != nil
    }

    func reorder(_ job: TransferJob, offset: Int) {
        if let (from, to) = pendingSwap(job, offset: offset) { jobs.swapAt(from, to) }
    }

    private func pendingSwap(_ job: TransferJob, offset: Int) -> (Int, Int)? {
        let pending = jobs.indices.reversed().filter { jobs[$0].scheduled }
        guard let from = pending.firstIndex(where: { jobs[$0].id == job.id }), pending.indices.contains(from + offset) else {
            return nil
        }
        return (pending[from], pending[from + offset])
    }

    func retry(_ job: TransferJob) {
        guard job.eligibleForRetry, accepts(job) else { return }
        for index in job.items.indices where job.items[index].state == .failed || job.items[index].state == .waiting {
            job.items[index].state = .waiting
            job.items[index].message = nil
        }
        job.flag = CancellationFlag()
        job.cancelled = false
        job.scheduled = true
        jobs.removeAll { $0.id == job.id }
        jobs.insert(job, at: 0)
        startNext()
    }

    func retryArchive(_ job: TransferJob, password: String) {
        guard job.eligibleForRetry, job.needsArchivePreparation, let archive = job.archive, archive.acceptsPassword else { return }
        job.archive = ArchiveTask(work: archive.work, sources: archive.sources, password: password)
        retry(job)
    }

    private func startNext() {
        guard !processing, !undoing, !pauseRequested, let job = jobs.last(where: \.scheduled) else { return }
        processing = true
        job.scheduled = false
        job.running = true
        Task {
            await run(job)
            atFileBoundary = false
            job.running = false
            processing = false
            startNext()
        }
    }

    private func waitAtBoundary(_ job: TransferJob) async {
        while pauseRequested && !job.flag.isCancelled {
            atFileBoundary = true
            await withCheckedContinuation { boundaryWaiter = $0 }
        }
        atFileBoundary = false
    }

    private func releaseBoundary() {
        let waiter = boundaryWaiter
        boundaryWaiter = nil
        waiter?.resume()
    }

    private func run(_ job: TransferJob) async {
        if job.needsArchivePreparation, let archive = job.archive, !(await prepare(archive, for: job)) { return }
        var addedUndo: [UndoRecord] = []
        var attemptCompleted = 0
        var touched: Set<URL> = []
        var uncertain: Set<URL> = []
        func flushChanges() {
            var change = DirectoryChange(roots: uncertain, immediate: true)
            change.flush = touched
            DirectoryChanges.shared.submit(change)
            uncertain.removeAll()
        }
        defer { flushChanges() }
        for index in job.items.indices where job.items[index].state == .waiting {
            job.currentItem = nil
            if pauseRequested { flushChanges() }
            await waitAtBoundary(job)
            if job.flag.isCancelled { break }
            guard !RemoteMounts.shared.isUnverifiedMountDestination(job.target.url) else {
                markWaitingForVolume(job)
                break
            }
            let item = job.items[index]
            job.currentItem = item.id
            let targetReference = job.targetReference
            let flag = job.flag
            let stage = DirectoryMetrics.begin("Transfer Preflight")
            let targetInfo = try? await FileWorker.run {
                try flag.check()
                guard let target = targetReference.location.availableURL, let original = targetReference.location.volume else {
                    throw FileProblem("目标卷已断开")
                }
                let volume = try VolumeReference(target)
                guard volume.uuid == original.uuid else { throw FileProblem("目标卷已更换") }
                return (target, volume)
            }
            DirectoryMetrics.end("Transfer Preflight", stage)
            if flag.isCancelled { break }
            guard let (target, volume) = targetInfo else {
                markWaitingForVolume(job)
                break
            }
            job.bytes = 0
            job.itemSize = 0
            job.items[index].state = .copying
            do {
                let (source, identity) = try await FileWorker.run {
                    try flag.check()
                    let source = try item.reference.resolve()
                    return (source, try FileIdentity(source))
                }
                try flag.check()
                guard job.currentItem == item.id else { throw CancellationError() }
                job.itemSize = identity.directory || identity.symbolicLink ? 0 : identity.size
                var choice: ConflictChoice? = job.keepsBothOnConflict ? .keepBoth : nil
                var expected: FileIdentity?
                let kind = job.kind
                let plan = job.update
                let pauseGate = copyPauseGate
                let isDirectory = identity.directory
                transferItem: while true {
                    guard !RemoteMounts.shared.isUnverifiedMountDestination(target) else {
                        throw FileProblem("目标系统卷不可用，请重新挂载或选择其他目录。")
                    }
                    let currentChoice = choice
                    let currentIdentity = expected
                    let transferProgress = TransferProgress<Int64>()
                    let outcome = try await FileWorker.run(pausable: isDirectory) {
                        let progress: (Int64) -> Void = { bytes in
                            guard transferProgress.record(bytes) else { return }
                            Task { @MainActor in
                                if job.currentItem == item.id, let value = transferProgress.value { job.bytes = value }
                            }
                        }
                        if let plan, let path = item.comparisonPath {
                            return try plan.apply(path: path, cancel: flag, onProgress: progress)
                        }
                        try targetReference.verify(target)
                        try item.reference.verify(source)
                        return try FileOperations.transfer(source, to: target, kind: kind, targetVolume: volume,
                            cancel: flag, choice: currentChoice, expectedTarget: currentIdentity,
                            onFileBoundary: {
                                guard isDirectory else { return }
                                pauseGate.wait(cancel: flag) { waiting in
                                    Task { @MainActor in
                                        if job.currentItem == item.id { self.atFileBoundary = waiting && self.pauseRequested && !flag.isCancelled }
                                    }
                                }
                            }, onTemporaryPath: { url, active in
                                DirectoryTemporaryPaths.shared.set(url, active: active)
                                if !active, (try? FileIdentity.existing(url)) != nil {
                                    Task { @MainActor in DirectoryChanges.shared.submit(DirectoryChange(paths: [url])) }
                                }
                            }, onProgress: progress)
                    }
                    if let value = transferProgress.value { job.bytes = value }
                    switch outcome {
                    case .conflict(let conflict):
                        flushChanges()
                        try flag.check()
                        choice = conflictChoice?(conflict) ?? resolve(conflict)
                        expected = conflict.targetIdentity
                        if choice == .cancel { flag.cancel(); throw CancellationError() }
                    case .skipped:
                        job.items[index].state = .skipped
                        job.items[index].message = "同名项目 · 已选择跳过"
                        break transferItem
                    case .finished(let result):
                        DirectoryMetrics.event("Transfer Committed", count: 1)
                        job.items[index].state = .completed
                        job.items[index].destination = result.destination
                        job.items[index].message = result.warning
                        if let record = result.undo {
                            addedUndo.append(record)
                            if job.kind == .move, record.identity.directory {
                                Library.shared.followMovedQuickAccessFolders([(source, result.destination)])
                            }
                        }
                        if let stackID = item.stackID, result.warning == nil { removeFromStack(stackID) }
                        var paths = [result.destination]
                        if kind == .move { paths.append(source) }
                        var parent = result.destination.deletingLastPathComponent()
                        while parent.path != target.path, parent.pathComponents.starts(with: target.pathComponents) {
                            paths.append(parent)
                            parent.deleteLastPathComponent()
                        }
                        touched.formUnion(paths.map { $0.deletingLastPathComponent() })
                        DirectoryChanges.shared.submit(DirectoryChange(paths: paths))
                        attemptCompleted += 1
                        break transferItem
                    }
                }
            } catch is CancellationError {
                uncertain.insert(target)
                if job.kind == .move { uncertain.insert(item.source.url.deletingLastPathComponent()) }
                job.cancelled = true
                job.items[index].state = .waiting
                job.items[index].message = "任务已取消，可重试"
            } catch {
                uncertain.insert(target)
                if job.kind == .move { uncertain.insert(item.source.url.deletingLastPathComponent()) }
                job.items[index].state = .failed
                job.items[index].message = error.localizedDescription
            }
            updateStack(job, index: index)
        }
        if job.flag.isCancelled {
            job.cancelled = true
            markCancelledItems(job)
            job.staging = nil
        }
        if !addedUndo.isEmpty { undoAction = UndoAction(title: "撤销移动", records: addedUndo) }
        job.currentItem = nil
        let target = job.target.availableURL
        if job.waiting == 0 && job.failed == 0 {
            job.staging = nil
            job.archive = nil
        }
        if job.update != nil || job.archiveTitle != nil {
            notice = OperationNotice(title: "\(job.title) · \(job.summary)", location: attemptCompleted > 0 ? target : nil)
        } else if attemptCompleted > 0 && job.failed == 0 && job.skipped == 0 && job.waiting == 0
            && !job.items.contains(where: { $0.message != nil }) {
            notice = OperationNotice(title: "已将 \(attemptCompleted) 项\(job.kind == .copy ? "复制到" : "移至") \(job.target.name)", location: target)
        } else {
            notice = OperationNotice(title: "\(job.kind.title) · \(job.summary)", location: attemptCompleted > 0 ? target : nil)
        }
    }

    private func markWaitingForVolume(_ job: TransferJob) {
        for pending in job.items.indices where job.items[pending].state == .waiting {
            job.items[pending].message = "等待连接「\(job.target.volume?.name ?? job.target.name)」"
            updateStack(job, index: pending)
        }
    }

    private func prepare(_ archive: ArchiveTask, for job: TransferJob) async -> Bool {
        await waitAtBoundary(job)
        let flag = job.flag
        guard let index = job.items.firstIndex(where: { $0.state == .waiting }),
              let first = archive.sources.first else { return false }
        let item = job.items[index]
        let expected = job.archiveIdentity
        let target = job.targetReference
        let pauseGate = copyPauseGate
        job.currentItem = item.id
        job.bytes = 0
        job.items[index].state = .copying
        defer { job.currentItem = nil }
        do {
            guard !RemoteMounts.shared.isUnverifiedMountDestination(target.location.url) else {
                throw FileProblem("归档目标系统卷不可用，请重新挂载或选择其他目录。")
            }
            let transferProgress = TransferProgress<Int64>()
            let (prepared, identity) = try await FileWorker.run(pausable: true) {
                try flag.check()
                _ = try target.resolve()
                let identity: FileIdentity?
                if case .extract = archive.work {
                    identity = try FileIdentity(first.resolve())
                    if let expected, identity != expected {
                        throw FileProblem("源归档已变更，请重新创建解压任务。")
                    }
                } else { identity = nil }
                let staging = try archive.prepare(cancel: flag, onFileBoundary: {
                    pauseGate.wait(cancel: flag) { waiting in
                        Task { @MainActor in
                            if job.currentItem == item.id { self.atFileBoundary = waiting && self.pauseRequested && !flag.isCancelled }
                        }
                    }
                }) { bytes in
                    guard transferProgress.record(bytes) else { return }
                    Task { @MainActor in
                        if job.currentItem == item.id, let value = transferProgress.value { job.bytes = value }
                    }
                }
                if let identity, try FileIdentity(first.resolve()) != identity {
                    throw FileProblem("准备期间源归档已变更。")
                }
                return (staging, identity)
            }
            try flag.check()
            if let value = transferProgress.value { job.bytes = value }
            job.staging = prepared
            job.archiveIdentity = identity
            if item.archiveSource == nil {
                job.items = prepared.entries.map {
                    TransferItem(reference: FileReference($0), archiveSource: item.source)
                }
            } else {
                let entries = Dictionary(uniqueKeysWithValues: prepared.entries.map { ($0.lastPathComponent, $0) })
                job.items[index].state = .waiting
                for pending in job.items.indices where job.items[pending].state == .waiting {
                    if let path = entries[job.items[pending].reference.location.url.lastPathComponent] {
                        job.items[pending].reference = FileReference(path)
                    } else {
                        job.items[pending].state = .failed
                        job.items[pending].message = "源归档缺少预览中的项目。"
                    }
                }
            }
            return true
        } catch is CancellationError {
            job.cancelled = true
            job.items[index].state = .waiting
            markCancelledItems(job)
        } catch {
            job.items[index].state = .waiting
            for pending in job.items.indices where job.items[pending].state == .waiting {
                job.items[pending].state = .failed
                job.items[pending].message = error.localizedDescription
            }
        }
        notice = OperationNotice(title: "\(job.title) · \(job.summary)")
        return false
    }

    private func markCancelledItems(_ job: TransferJob) {
        for index in job.items.indices where job.items[index].state == .waiting {
            job.items[index].message = "任务已取消，可重试"
            updateStack(job, index: index)
        }
    }

    private func updateStack(_ job: TransferJob, index: Int) {
        guard let stackID = job.items[index].stackID,
              let row = stack.firstIndex(where: { $0.id == stackID }) else { return }
        stack[row].reason = job.items[index].message
    }

    private func resolve(_ conflict: TransferConflict) -> ConflictChoice {
        let alert = NSAlert()
        alert.messageText = "存在同名项目"
        alert.informativeText = [describe("来源", conflict.source), describe("目标", conflict.target),
                                 conflict.canReplace ? "替换会覆盖原目标文件，无法撤销。" : "同名目录可以跳过或保留两份。"].joined(separator: "\n\n")
        alert.addButton(withTitle: "保留两份")
        alert.addButton(withTitle: "跳过")
        if conflict.canReplace { alert.addButton(withTitle: "替换").hasDestructiveAction = true }
        alert.addButton(withTitle: "取消任务").keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .keepBoth
        case .alertSecondButtonReturn: return .skip
        case .alertThirdButtonReturn where conflict.canReplace: return .replace
        default: return .cancel
        }
    }

    private func describe(_ heading: String, _ entry: FileEntry) -> String {
        let time = entry.modified?.formatted(date: .numeric, time: .shortened) ?? "—"
        return "\(heading) · \(entry.name)\n\(entry.sizeLabel) · \(time)\n\(entry.url.path)"
    }

    func recordUndo(_ record: UndoRecord, title: String) {
        recordUndo([record], title: title)
    }

    @discardableResult
    func recordUndo(_ records: [UndoRecord], title: String) -> UUID? {
        guard !records.isEmpty else { return nil }
        let action = UndoAction(title: title, records: records)
        undoAction = action
        return action.id
    }

    func undo() {
        guard var action = undoAction, !undoing, !running else { return }
        undoing = true
        Task {
            var remaining: [UndoRecord] = []
            var failures: [String] = []
            var touched: Set<URL> = []
            for record in action.records.reversed() {
                do {
                    let alternate = try restoreLocation(record)
                    let current = record.currentVolume.resolve(record.current) ?? record.current
                    let restored = try await FileWorker.run { try FileOperations.restore(record, alternate: alternate) }
                    if record.identity.directory { Library.shared.followMovedQuickAccessFolders([(current, restored)]) }
                    touched.formUnion([current.deletingLastPathComponent(), restored.deletingLastPathComponent()])
                    var change = DirectoryChange()
                    change.recordRename(from: current, to: restored, identity: record.identity)
                    DirectoryChanges.shared.submit(change)
                } catch is CancellationError {
                    remaining.append(record)
                } catch {
                    remaining.append(record)
                    failures.append(error.localizedDescription)
                }
            }
            var change = DirectoryChange(immediate: true)
            change.flush = touched
            DirectoryChanges.shared.submit(change)
            action.records = Array(remaining.reversed())
            if undoAction?.id == action.id { undoAction = remaining.isEmpty ? nil : action }
            undoing = false
            startNext()
            if !failures.isEmpty {
                notice = OperationNotice(title: failures.joined(separator: " · "))
                showError("部分项目无法撤销", failures.joined(separator: "\n"))
            } else if remaining.isEmpty {
                notice = OperationNotice(title: "已\(action.title)")
            }
        }
    }

    private func restoreLocation(_ record: UndoRecord) throws -> URL? {
        guard let original = record.originalVolume.resolve(record.original) else { return nil }
        guard let existing = try FileIdentity.existing(original) else { return nil }
        if FileOperations.isCaseOnlyRename(record.current, to: original), existing.sameObject(as: record.identity) { return nil }
        let alert = NSAlert()
        alert.messageText = "原位置已被占用"
        alert.informativeText = "「\(original.lastPathComponent)」已存在。请选择恢复名称或其他位置。"
        alert.addButton(withTitle: "选择恢复位置")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
        let parent = original.deletingLastPathComponent()
        if record.identity.directory {
            let panel = NSOpenPanel()
            panel.message = "选择要恢复到的目录"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.directoryURL = parent
            guard panel.runModal() == .OK, let directory = panel.url else { throw CancellationError() }
            let field = NSTextField()
            field.stringValue = "\(original.lastPathComponent)（恢复）"
            field.frame.size = NSSize(width: 320, height: 24)
            let name = NSAlert()
            name.messageText = "恢复文件夹名称"
            name.accessoryView = field
            name.addButton(withTitle: "恢复")
            name.addButton(withTitle: "取消")
            name.window.initialFirstResponder = field
            guard name.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
            return directory.appendingPathComponent(try FileOperations.validatedName(field.stringValue))
        }
        let panel = NSSavePanel()
        panel.message = "为恢复的文件选择一个未占用的名称"
        panel.directoryURL = parent
        let ext = original.pathExtension
        panel.nameFieldStringValue = original.deletingPathExtension().lastPathComponent + "（恢复）" + (ext.isEmpty ? "" : ".\(ext)")
        guard panel.runModal() == .OK, let url = panel.url else { throw CancellationError() }
        return url
    }
}

@MainActor
func showError(_ title: String, _ detail: String) {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = title
    alert.informativeText = detail
    alert.addButton(withTitle: "好")
    if let window = NSApp.keyWindow, window.attachedSheet == nil {
        alert.beginSheetModal(for: window)
    } else {
        alert.runModal()
    }
}
