import AppKit
import FileCore
import Observation

enum FileWorker {
    private static let queue = DispatchQueue(label: "com.macosplorer.file-operations", qos: .userInitiated)

    static func run<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try operation() }) }
        }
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
    let reference: FileReference
    var stackID: UUID?
    var source: LocationReference { reference.location }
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
    var target: LocationReference { targetReference.location }
    var items: [TransferItem]
    var running = false
    var scheduled = true
    var cancelled = false
    var bytes: Int64 = 0
    var itemSize: Int64 = 0
    var currentItem: UUID?
    var flag = CancellationFlag()
    var completed: Int { items.filter { $0.state == .completed }.count }
    var skipped: Int { items.filter { $0.state == .skipped }.count }
    var failed: Int { items.filter { $0.state == .failed }.count }
    var waiting: Int { items.filter { $0.state == .waiting }.count }
    var eligibleForRetry: Bool { !running && !scheduled && items.contains { $0.state == .failed || $0.state == .waiting } }
    var summary: String {
        "\(completed) 完成 · \(skipped) 跳过 · \(failed) 失败 · \(waiting) 未处理"
    }

    init(kind: TransferKind, target: URL, items: [TransferItem]) {
        self.kind = kind
        targetReference = FileReference(target, follow: true)
        self.items = items
    }
}

struct OperationNotice {
    let title: String
    var location: URL?
}

struct UndoAction {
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
    var revision = 0
    var running: Bool { jobs.contains { $0.running || $0.scheduled } }
    private var processing = false

    private init() {}

    func activeTransfers(on volume: VolumeReference) -> [TransferJob] {
        func matches(_ other: VolumeReference?) -> Bool {
            if let uuid = volume.uuid { return other?.uuid == uuid }
            return other == volume
        }
        return jobs.filter { job in
            (job.running || job.scheduled) && (matches(job.target.volume) ||
                job.items.contains { ($0.state == .waiting || $0.state == .copying) && matches($0.source.volume) })
        }
    }

    func addToStack(_ urls: [URL]) {
        var known = Set(stack.map(\.location.id))
        let added = urls.filter { known.insert($0.path).inserted }.map { StackItem(reference: FileReference($0)) }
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
        guard !items.isEmpty else { return }
        let job = TransferJob(kind: kind, target: target, items: items)
        jobs.insert(job, at: 0)
        startNext()
    }

    func cancel(_ job: TransferJob) {
        job.flag.cancel()
        job.cancelled = true
        if !job.running { job.scheduled = false }
    }

    func retry(_ job: TransferJob) {
        guard job.eligibleForRetry else { return }
        for index in job.items.indices where job.items[index].state == .failed || job.items[index].state == .waiting {
            job.items[index].state = .waiting
            job.items[index].message = nil
        }
        job.flag = CancellationFlag()
        job.cancelled = false
        job.scheduled = true
        startNext()
    }

    private func startNext() {
        guard !processing, let job = jobs.last(where: \.scheduled) else { return }
        processing = true
        job.scheduled = false
        job.running = true
        Task {
            await run(job)
            job.running = false
            processing = false
            startNext()
        }
    }

    private func run(_ job: TransferJob) async {
        var addedUndo: [UndoRecord] = []
        var attemptCompleted = 0
        for index in job.items.indices where job.items[index].state == .waiting {
            if job.flag.isCancelled { break }
            guard let target = job.target.availableURL,
                  let originalVolume = job.target.volume,
                  let volume = try? VolumeReference(target),
                  volume.uuid == originalVolume.uuid else {
                for pending in job.items.indices where job.items[pending].state == .waiting {
                    job.items[pending].message = "等待连接「\(job.target.volume?.name ?? job.target.name)」"
                    updateStack(job, index: pending)
                }
                break
            }
            let item = job.items[index]
            job.currentItem = item.id
            job.bytes = 0
            job.itemSize = 0
            job.items[index].state = .copying
            do {
                let source = try item.reference.resolve()
                job.itemSize = Int64((try? FileEntry(source))?.size ?? 0)
                var choice: ConflictChoice?
                var expected: FileIdentity?
                let kind = job.kind
                let flag = job.flag
                let targetReference = job.targetReference
                transferItem: while true {
                    let currentChoice = choice
                    let currentIdentity = expected
                    let outcome = try await FileWorker.run {
                        try targetReference.verify(target)
                        try item.reference.verify(source)
                        return try FileOperations.transfer(source, to: target, kind: kind, targetVolume: volume,
                            cancel: flag, choice: currentChoice, expectedTarget: currentIdentity) { bytes in
                                Task { @MainActor in
                                    if job.currentItem == item.id { job.bytes = bytes }
                                }
                            }
                    }
                    switch outcome {
                    case .conflict(let conflict):
                        try flag.check()
                        choice = resolve(conflict)
                        expected = conflict.targetIdentity
                        if choice == .cancel { flag.cancel(); throw CancellationError() }
                    case .skipped:
                        job.items[index].state = .skipped
                        job.items[index].message = "同名项目 · 已选择跳过"
                        break transferItem
                    case .finished(let result):
                        job.items[index].state = .completed
                        job.items[index].destination = result.destination
                        job.items[index].message = result.warning
                        if let record = result.undo { addedUndo.append(record) }
                        if let stackID = item.stackID, result.warning == nil { removeFromStack(stackID) }
                        attemptCompleted += 1
                        revision += 1
                        break transferItem
                    }
                }
            } catch is CancellationError {
                job.cancelled = true
                job.items[index].state = .waiting
                job.items[index].message = "任务已取消，可重试"
            } catch {
                job.items[index].state = .failed
                job.items[index].message = error.localizedDescription
            }
            updateStack(job, index: index)
        }
        if job.cancelled {
            for index in job.items.indices where job.items[index].state == .waiting && job.items[index].message == nil {
                job.items[index].message = "任务已取消，可重试"
                updateStack(job, index: index)
            }
        }
        if !addedUndo.isEmpty { undoAction = UndoAction(title: "撤销移动", records: addedUndo) }
        job.currentItem = nil
        let target = job.target.availableURL
        if attemptCompleted > 0 && job.failed == 0 && job.skipped == 0 && job.waiting == 0
            && !job.items.contains(where: { $0.message != nil }) {
            notice = OperationNotice(title: "已将 \(attemptCompleted) 项\(job.kind == .copy ? "复制到" : "移至") \(job.target.name)", location: target)
        } else {
            notice = OperationNotice(title: "\(job.kind.title) · \(job.summary)", location: attemptCompleted > 0 ? target : nil)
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
        undoAction = UndoAction(title: title, records: [record])
    }

    func undo() {
        guard var action = undoAction, !undoing, !running else { return }
        undoing = true
        Task {
            var remaining: [UndoRecord] = []
            var failures: [String] = []
            for record in action.records.reversed() {
                do {
                    let alternate = try restoreLocation(record)
                    _ = try await FileWorker.run { try FileOperations.restore(record, alternate: alternate) }
                    revision += 1
                } catch is CancellationError {
                    remaining.append(record)
                } catch {
                    remaining.append(record)
                    failures.append(error.localizedDescription)
                }
            }
            action.records = Array(remaining.reversed())
            undoAction = remaining.isEmpty ? nil : action
            undoing = false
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
