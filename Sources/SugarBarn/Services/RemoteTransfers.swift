import AppKit
import FileCore
import Observation

@MainActor
@Observable
final class RemoteTransfers {
    static let shared = RemoteTransfers()
    private(set) var items: [RemoteFileTask] = []
    private(set) var activeID: UUID?
    private(set) var paused = false
    private(set) var notice: String?
    private let journal: RemoteTransferJournal
    private let sessions: RemoteSessions
    @ObservationIgnored private var pending: [UUID] = []
    @ObservationIgnored private var flag: CancellationFlag?

    init(journal: RemoteTransferJournal = .init(), sessions: RemoteSessions? = nil) {
        self.journal = journal
        self.sessions = sessions ?? .shared
        do { items = try journal.load() }
        catch { notice = "无法读取远程传输记录 · " + error.localizedDescription }
    }

    func add(_ tasks: [RemoteFileTask]) throws {
        if let issue = tasks.lazy.compactMap({ self.admissionIssue($0) }).first { throw FileProblem(issue) }
        try append(tasks)
    }

    func prepareAction(_ action: RemoteAction) async -> [RemoteFileTask] {
        var prepared: [RemoteFileTask] = []
        for step in action.steps {
            if Task.isCancelled { return [] }
            var item = step.task()
            item.actionName = action.name
            do {
                if let issue = step.configurationIssue(in: Library.shared) ?? admissionIssue(item) { throw FileProblem(issue) }
                item = try await checkActionSource(item)
            } catch {
                item.state = .failed
                item.reason = error.localizedDescription
            }
            prepared.append(item)
        }
        return prepared
    }

    private func checkActionSource(_ task: RemoteFileTask) async throws -> RemoteFileTask {
        var checked = task
        let local = try validatedLocal(task)
        if task.direction == .upload {
            checked.localSourceVersion = try checkedUploadSource(task, at: local.item)
        } else if task.legacy != true {
            guard let mapping = Library.shared.remoteMappings.first(where: { $0.id == task.mappingID }),
                  let parent = task.remote.parent() else { throw FileProblem("远程来源不可用。") }
            let transport = try await sessions.connect(mapping, reason: .explicit)
            guard transport.endpoint.peer == task.connectionPeer else { throw FileProblem("实际 SSH 端点已变化。") }
            let cancel = CancellationFlag()
            checked.remoteSourceVersion = try await withTaskCancellationHandler {
                try await Task.detached {
                    if task.scope.independent != true {
                        try RemoteSessions.verifyRoot(of: parent, mapping: mapping, transport: transport, cancel: cancel)
                    }
                    guard let source = try SFTPFileTransfer.remoteAttributes(task.remote, on: transport.client, cancel: cancel),
                          source.regularFile || (source.directory && task.kind == .copy) else {
                        throw FileProblem("远程来源不存在或无法按此动作下载。")
                    }
                    return source
                }.value
            } onCancel: { cancel.cancel() }
        }
        return checked
    }

    func addAction(_ action: RemoteAction, prepared: [RemoteFileTask]) throws {
        guard Library.shared.remoteActions.contains(action) else {
            throw FileProblem("此动作已修改或移除。请重新打开预览。")
        }
        guard prepared.count == action.steps.count else { throw FileProblem("请等待来源检查完成。") }
        let tasks = zip(action.steps, prepared).map { step, prepared in
            var item = prepared
            if let issue = step.configurationIssue(in: Library.shared) ?? admissionIssue(item) {
                item.state = .failed
                item.reason = issue
            }
            return item
        }
        try append(tasks)
    }

    func admissionIssue(_ task: RemoteFileTask) -> String? {
        if releasePending(task) { return "远程连接正在断开或系统卷正在推出。" }
        if mountDestinationUnavailable(task) { return "下载目标系统卷不可用。请重新挂载或选择其他目录。" }
        return nil
    }

    private func append(_ tasks: [RemoteFileTask]) throws {
        guard !tasks.isEmpty else { return }
        try journal.save(items + tasks)
        items += tasks
        pending += tasks.filter { $0.state == .waiting }.map(\.id)
        start()
    }

    func prepareRetry(_ task: RemoteFileTask) async throws -> RemoteFileTask {
        if let issue = retryIssue(task) { throw FileProblem(issue) }
        return task.needsActionSourceCheck ? try await checkActionSource(task) : task
    }

    @discardableResult
    func retry(_ id: UUID, checked: RemoteFileTask? = nil) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].needsWork,
              !pending.contains(id), activeID != id else { return false }
        var task = items[index]
        if let issue = retryIssue(task) {
            showError("暂时无法重试", issue)
            return false
        }
        if task.needsActionSourceCheck {
            guard let checked, checked.id == id, !checked.needsActionSourceCheck else { return false }
            task.localSourceVersion = checked.localSourceVersion
            task.remoteSourceVersion = checked.remoteSourceVersion
        }
        task.state = .waiting
        task.reason = nil
        var updated = items
        updated[index] = task
        do { try journal.save(updated) }
        catch {
            showError("无法保存重试任务", error.localizedDescription)
            return false
        }
        items = updated
        pending.append(id)
        start()
        return true
    }

    func retryIssue(_ task: RemoteFileTask) -> String? {
        if let issue = admissionIssue(task) { return issue }
        guard let mapping = Library.shared.remoteMappings.first(where: { $0.id == task.mappingID && $0.enabled }),
              mapping.connectionID == task.connectionID, mapping.remoteRoot == task.mappingRoot else {
            return "此任务的远程映射已变更或停用。"
        }
        if let endpoint = sessions.endpoint(for: mapping), endpoint.peer != task.connectionPeer {
            return "此任务原来的 SSH 端点已变化。"
        }
        if mapping.readOnly && (task.direction == .upload || task.kind == .move) { return "远程映射为只读。" }
        do {
            let local = try validatedLocal(task)
            if task.direction == .upload && !task.didPublish {
                _ = try checkedUploadSource(task, at: local.item)
            }
            return nil
        }
        catch { return error.localizedDescription }
    }

    func canChooseNewDownloadDestination(_ task: RemoteFileTask) -> Bool {
        guard let current = items.first(where: { $0.id == task.id }), current.direction == .download,
              current.kind == .copy, !current.didPublish, current.needsWork,
              activeID != current.id, !pending.contains(current.id) else { return false }
        return (try? validatedLocal(current)) == nil
    }

    func retryDownload(_ task: RemoteFileTask, to directory: URL) async throws {
        guard canChooseNewDownloadDestination(task) else { throw FileProblem("此任务的下载目标仍可使用。") }
        var replacement = RemoteFileTask(mappingID: task.mappingID, connectionID: task.connectionID, connectionPeer: task.connectionPeer,
            mappingRoot: task.mappingRoot, direction: .download, kind: .copy, local: LocationReference(directory),
            localDirectory: try FileIdentity(directory, follow: true), remote: task.remote, scope: task.scope, legacy: task.legacy)
        replacement.actionName = task.actionName
        replacement.remoteSourceVersion = task.remoteSourceVersion
        replacement = try await prepareRetry(replacement)
        try Task.checkCancellation()
        guard canChooseNewDownloadDestination(task) else { throw FileProblem("原下载任务状态已变化，请重新核对。") }
        try add([replacement])
    }

    func setPaused(_ value: Bool) {
        paused = value
        if !value { start() }
    }

    func cancel(_ id: UUID) {
        if activeID == id { flag?.cancel() }
        else if let index = pending.firstIndex(of: id) {
            pending.remove(at: index)
            if let item = items.firstIndex(where: { $0.id == id }) {
                items[item].state = .failed
                items[item].reason = "任务已取消，可重试。"
                try? journal.save(items)
            }
        }
    }

    func activeTasks(in mapping: UUID, at root: URL? = nil) -> [RemoteFileTask] {
        items.filter { item in
            (item.id == activeID || pending.contains(item.id)) &&
            (item.mappingID == mapping || root.map { RemoteMounts.contains(item.local.url, in: $0) } == true)
        }
    }

    func cancelTasks(in mapping: UUID) {
        for task in activeTasks(in: mapping) { cancel(task.id) }
    }

    private func releasePending(_ task: RemoteFileTask) -> Bool {
        RemoteMounts.shared.releasing.contains(task.mappingID) || RemoteMounts.shared.isReleasing(task.local.url)
    }

    private func mountDestinationUnavailable(_ task: RemoteFileTask) -> Bool {
        task.direction == .download && RemoteMounts.shared.isUnverifiedMountDestination(task.local.url)
    }

    func isScheduled(_ id: UUID) -> Bool { pending.contains(id) }

    private func start() {
        guard !paused, activeID == nil, let id = pending.first else { return }
        pending.removeFirst()
        guard let task = items.first(where: { $0.id == id }), task.needsWork else { start(); return }
        let flag = CancellationFlag()
        self.flag = flag
        activeID = id
        Task {
            do { try await run(task, flag: flag) }
            catch {
                if let index = items.firstIndex(where: { $0.id == id }) {
                    if items[index].didPublish { items[index].state = .published }
                    else { items[index].state = error is SFTPConnectionInterrupted ? .interrupted : .failed }
                    items[index].reason = error is CancellationError ? "传输已停止，可在核对后重试。" : error.localizedDescription
                    do { try journal.save(items) }
                    catch { notice = "无法保存远程传输状态 · " + error.localizedDescription }
                }
            }
            self.flag = nil
            activeID = nil
            if let completed = items.first(where: { $0.id == id }) {
                var paths: [URL] = []
                if let destination = completed.localDestination { paths.append(destination) }
                if completed.direction == .upload, completed.kind == .move, completed.didPublish {
                    paths.append(completed.local.url)
                }
                var change = DirectoryChange(paths: paths, immediate: true)
                if completed.direction == .upload, let parent = completed.remoteDestination?.parent() {
                    change.remoteParentsByConnection[completed.connectionID, default: []].insert(parent)
                } else if completed.direction == .download, completed.kind == .move, completed.didPublish,
                          let parent = completed.remote.parent() {
                    change.remoteParentsByConnection[completed.connectionID, default: []].insert(parent)
                }
                DirectoryChanges.shared.submit(change)
            }
            start()
        }
    }

    private func run(_ task: RemoteFileTask, flag: CancellationFlag) async throws {
        guard let mapping = Library.shared.remoteMappings.first(where: { $0.id == task.mappingID && $0.enabled }),
              mapping.connectionID == task.connectionID, task.scope.mappingID == mapping.id, mapping.remoteRoot == task.mappingRoot else {
            throw FileProblem("映射已变更或移除，请重新选择源和目标。")
        }
        if task.direction == .upload || task.kind == .move {
            guard !mapping.readOnly else { throw FileProblem("远程映射为只读。") }
        }
        if task.legacy == true {
            try await runLegacy(task, mapping: mapping, flag: flag)
            return
        }
        let transport = try await sessions.connect(mapping, reason: .explicit)
        guard task.connectionPeer == transport.endpoint.peer else { throw FileProblem("实际 SSH 端点已变化，请重新排队。") }
        do {
            try await transfer(task, mapping: mapping, transport: transport, flag: flag)
        } catch let error as SFTPConnectionInterrupted {
            sessions.transportFailed(transport, error: error)
            throw error
        }
    }

    private func transfer(_ recorded: RemoteFileTask, mapping: RemoteMapping,
                          transport: RemoteTransport, flag: CancellationFlag) async throws {
        var task = recorded
        let revision = sessions.revisions[mapping.id, default: 0]
        let local = try validatedLocal(task)
        let server = transport.client
        let remoteParent = task.direction == .upload ? task.scope.path : task.remote.parent()
        guard let remoteParent, task.scope.independent == true || remoteParent.relative(to: mapping.remoteRoot) != nil else {
            throw FileProblem("远程端不在原映射范围内。")
        }
        if task.scope.independent != true {
            try await Task.detached {
                try RemoteSessions.verifyRoot(of: remoteParent, mapping: mapping, transport: transport, cancel: flag)
            }.value
        }
        if task.direction == .download, task.remoteSourceVersion?.directory == true {
            try await downloadDirectory(task, in: local.directory, from: server, flag: flag)
            return
        }
        task.state = .transferring
        try update(task)
        let stagingRemote = try remoteParent.appending(task.temporaryName)
        let stagingLocal = local.directory.appendingPathComponent(task.temporaryName)
        let transferProgress = TransferProgress<UInt64>()
        let progress: @Sendable (UInt64) -> Void = { [id = task.id] bytes in
            guard transferProgress.record(bytes) else { return }
            Task { @MainActor in
                self.showProgress(transferProgress, for: id)
            }
        }

        if !task.didPublish, let verification = task.verification {
            let recovery = task
            let finished = try await Task.detached {
                if recovery.direction == .upload, let destination = recovery.remoteDestination,
                   try SFTPFileTransfer.remoteAttributes(stagingRemote, on: server, cancel: flag) == nil,
                   let attributes = try SFTPFileTransfer.remoteAttributes(destination, on: server, cancel: flag),
                   attributes.regularFile, attributes.size == verification.size {
                    return try SFTPFileTransfer.digest(destination, on: server, count: verification.size, cancel: flag) == verification.sha256
                }
                if recovery.direction == .download, let destination = recovery.localDestination,
                   try FileIdentity.existing(stagingLocal) == nil,
                   let actual = try FileIdentity.existing(destination), actual.size == Int64(exactly: verification.size) {
                    return try FileChecksum.sha256.compute(FileReference(destination), cancel: flag) == verification.hexDigest
                }
                return false
            }.value
            if finished {
                task.didPublish = true
                task.state = .published
                try update(task)
            }
        }

        if !task.didPublish, task.direction == .upload {
            try sessions.verifyWriteAccess(mapping, transport: transport, revision: revision)
            let expected = try FileIdentity(local.item)
            if let selected = task.localSourceVersion, !selected.sameObject(as: expected) {
                throw FileProblem("本机来源对象已被替换，请重新选择文件。")
            }
            if task.actionName != nil, task.kind == .move, task.localSourceVersion != expected {
                throw FileProblem("移动来源自预览后已变更，请重新预览此远程动作。")
            }
            let choice = try await chooseRemote(task, parent: remoteParent, server: server, flag: flag)
            guard let (destination, replacing) = choice else {
                task.state = .skipped
                try update(task)
                return
            }
            let resume = task.localSourceVersion == expected || task.localSourceVersion == nil
            task.localSourceVersion = expected
            task.remoteDestination = destination
            task.verification = nil
            try update(task)
            let verified = try await Task.detached {
                try SFTPFileTransfer.upload(local.item, expected: expected, to: stagingRemote, on: server,
                                            allowResume: resume, cancel: flag, progress: progress)
            }.value
            task.bytes = transferProgress.value ?? task.bytes
            task.verification = verified
            try update(task)
            try sessions.verifyWriteAccess(mapping, transport: transport, revision: revision)
            try await Task.detached {
                guard try FileIdentity(local.item) == expected,
                      try SFTPFileTransfer.remoteAttributes(destination, on: server, cancel: flag) == replacing,
                      try server.attributes(of: stagingRemote, cancel: flag).regularFile,
                      try SFTPFileTransfer.digest(stagingRemote, on: server, count: verified.size, cancel: flag) == verified.sha256 else {
                    throw FileProblem("预览后的来源或同名目标已变更，请重试。")
                }
                try server.publish(stagingRemote, as: destination, replacing: replacing != nil, cancel: flag)
            }.value
            task.didPublish = true
            task.state = .published
            try update(task)
        } else if !task.didPublish {
            let source = task.remote
            let expected = try await Task.detached { try server.attributes(of: source, cancel: flag) }.value
            if task.kind == .move, task.remoteSourceVersion != expected {
                throw FileProblem("远程来源版本已改变，请重新选中要移动的项目。")
            }
            let choice = try chooseLocal(task, in: local.directory)
            guard let (destination, replacing) = choice else {
                task.state = .skipped
                try update(task)
                return
            }
            let resume = task.remoteSourceVersion == expected || task.remoteSourceVersion == nil
            task.remoteSourceVersion = expected
            task.localDestination = destination
            task.verification = nil
            try update(task)
            let localTarget = FileReference(location: task.local, follow: true)
            let volume = try VolumeReference(local.directory)
            let verified = try await Task.detached {
                try localTarget.verify(local.directory)
                return try SFTPFileTransfer.download(source, expected: expected, to: stagingLocal, from: server,
                                              allowResume: resume, cancel: flag, progress: progress)
            }.value
            task.bytes = transferProgress.value ?? task.bytes
            task.verification = verified
            try update(task)
            _ = try validatedLocal(task)
            try await Task.detached {
                try localTarget.verify(local.directory)
                let staged = try FileIdentity(stagingLocal)
                guard try FileChecksum.sha256.compute(FileReference(stagingLocal), cancel: flag) == verified.hexDigest else {
                    throw FileProblem("本机暂存文件已变更。")
                }
                guard try FileIdentity.existing(destination) == replacing else { throw FileProblem("目标在预览后已变更。") }
                let result = try FileOperations.transfer(stagingLocal, to: local.directory, name: destination.lastPathComponent, kind: .move,
                    targetVolume: volume, cancel: flag, choice: replacing == nil ? nil : .replace,
                    expectedTarget: replacing, expectedSource: staged)
                guard case .finished = result else { throw FileProblem("发布目标时出现名称冲突。") }
            }.value
            task.didPublish = true
            task.state = .published
            try update(task)
        }

        if task.kind == .move {
            let completed = task
            if task.direction == .upload {
                guard let final = completed.remoteDestination, let verified = completed.verification,
                      let original = completed.localSourceVersion else { throw FileProblem("缺少已提交目标的校验记录。") }
                if FileManager.default.fileExists(atPath: local.item.path) {
                    try await Task.detached {
                        guard try SFTPFileTransfer.digest(final, on: server, count: verified.size, cancel: flag) == verified.sha256,
                              try FileIdentity(local.item) == original,
                              try FileChecksum.sha256.compute(FileReference(local.item), cancel: flag) == verified.hexDigest else {
                            throw FileProblem("已提交目标或来源已改动，保留本机来源。")
                        }
                        try flag.check()
                        _ = try FileOperations.trash(local.item)
                    }.value
                }
            } else {
                try sessions.verifyWriteAccess(mapping, transport: transport, revision: revision)
                guard let final = completed.localDestination, let verified = completed.verification,
                      let expected = completed.remoteSourceVersion else { throw FileProblem("缺少已提交目标的校验记录。") }
                try await Task.detached {
                    if try SFTPFileTransfer.remoteAttributes(completed.remote, on: server, cancel: flag) == nil { return }
                    guard try FileChecksum.sha256.compute(FileReference(final), cancel: flag) == verified.hexDigest,
                          try server.attributes(of: completed.remote, cancel: flag) == expected,
                          try SFTPFileTransfer.digest(completed.remote, on: server, count: verified.size, cancel: flag) == verified.sha256 else {
                        throw FileProblem("已提交目标或来源已改动，保留远程来源。")
                    }
                    try await self.sessions.verifyWriteAccess(mapping, transport: transport, revision: revision)
                    try server.removeFile(completed.remote, cancel: flag)
                }.value
            }
        }
        task.state = .completed
        task.reason = task.verification.flatMap { $0.resumedAt > 0 ? "从 \($0.resumedAt) 字节处续传并已校验" : "已校验内容" }
        try update(task)
        notice = "已\(task.title) \(task.name)"
    }

    private func downloadDirectory(_ recorded: RemoteFileTask, in directory: URL, from server: SFTPClient,
                                   flag: CancellationFlag) async throws {
        guard recorded.kind == .copy else { throw FileProblem("远程目录可以下载副本。") }
        var task = recorded
        let token = task.directoryStageToken ?? UUID()
        let staging = directory.appendingPathComponent(task.temporaryName + "-" + token.uuidString, isDirectory: true)
        let localTarget = FileReference(location: task.local, follow: true)
        let volume = try VolumeReference(directory)
        let source = task.remote
        if let existing = task.directoryVerification, let destination = task.localDestination,
           try FileIdentity.existing(staging) == nil,
           let expected = task.directoryStagingIdentity,
           try FileIdentity.existing(destination)?.sameObject(as: expected) == true {
            try await Task.detached {
                try localTarget.verify(directory)
                try SFTPDirectoryTransfer.verifyLocal(destination, against: existing, cancel: flag)
            }.value
            task.didPublish = true
            task.state = .completed
            task.reason = nil
            try update(task)
            return
        }
        guard let (destination, _) = try chooseLocal(task, in: directory, allowReplacement: false) else {
            if let expected = task.directoryStagingIdentity,
               try FileIdentity.existing(staging)?.sameObject(as: expected) == true {
                try await Task.detached {
                    try localTarget.verify(directory)
                    guard try FileIdentity(staging).sameObject(as: expected) else { throw FileProblem("目录暂存位置已变更。") }
                    try FileManager.default.removeItem(at: staging)
                }.value
            }
            task.state = .skipped
            try update(task)
            return
        }
        let snapshot = try await Task.detached { try SFTPDirectoryTransfer.snapshot(source, on: server, cancel: flag) }.value
        let priorIdentity = task.directoryStagingIdentity
        let priorSnapshot = task.directorySnapshot
        if task.directoryStageToken == nil {
            task.directoryStageToken = token
            task.state = .transferring
            try update(task)
        }
        if priorSnapshot != nil, priorSnapshot != snapshot, let priorIdentity {
            try await Task.detached {
                try localTarget.verify(directory)
                if let existing = try FileIdentity.existing(staging) {
                    guard existing.sameObject(as: priorIdentity) else { throw FileProblem("目录暂存位置已变更。") }
                    try FileManager.default.removeItem(at: staging)
                }
            }.value
            task.directoryStagingIdentity = nil
            task.directorySnapshot = nil
            task.directoryVerification = nil
            try update(task)
        }
        if task.directoryStagingIdentity != nil, try FileIdentity.existing(staging) == nil {
            task.directoryStagingIdentity = nil
            try update(task)
        }
        let expectedIdentity = task.directoryStagingIdentity
        let identity = try await Task.detached {
            try localTarget.verify(directory)
            if let existing = try FileIdentity.existing(staging) {
                guard existing.directory else {
                    throw FileProblem("本机目录暂存位置已被占用。")
                }
                if let expectedIdentity {
                    guard expectedIdentity.sameObject(as: existing) else {
                        throw FileProblem("本机目录暂存位置已变更。")
                    }
                } else {
                    guard existing.mode & 0o777 == 0o700,
                          try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty else {
                        throw FileProblem("预留的本机目录暂存位置已被占用。")
                    }
                }
                return existing
            }
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            return try FileIdentity(staging)
        }.value
        task.directoryStagingIdentity = identity
        task.directorySnapshot = snapshot
        task.directoryVerification = nil
        task.remoteSourceVersion = snapshot.root
        task.localDestination = destination
        task.state = .transferring
        try update(task)
        let reference = FileReference(staging, follow: true)
        let id = task.id
        let transferProgress = TransferProgress<UInt64>()
        let verification = try await Task.detached {
            try localTarget.verify(directory)
            guard try FileIdentity(staging).sameObject(as: identity) else {
                throw FileProblem("本机目录暂存位置已变更。")
            }
            return try SFTPDirectoryTransfer.download(source, snapshot: snapshot, to: reference, on: server, cancel: flag) { bytes in
                guard transferProgress.record(bytes) else { return }
                Task { @MainActor [weak self] in
                    self?.showProgress(transferProgress, for: id)
                }
            }
        }.value
        task.bytes = transferProgress.value ?? task.bytes
        task.directoryVerification = verification
        try update(task)
        _ = try validatedLocal(task)
        try await Task.detached {
            try localTarget.verify(directory)
            try reference.verify(staging)
            try SFTPDirectoryTransfer.verifyLocal(staging, against: verification, cancel: flag)
            try SFTPDirectoryTransfer.applyLocalMetadata(staging, against: verification, cancel: flag)
            let result = try FileOperations.transfer(staging, to: directory, name: destination.lastPathComponent, kind: .move,
                                                     targetVolume: volume, cancel: flag, expectedSource: FileIdentity(staging))
            guard case .finished = result else { throw FileProblem("发布目录时目标出现同名项目。") }
        }.value
        task.didPublish = true
        task.state = .completed
        task.reason = nil
        try update(task)
    }

    private func validatedLocal(_ task: RemoteFileTask) throws -> (directory: URL, item: URL) {
        guard !mountDestinationUnavailable(task) else { throw FileProblem("下载目标系统卷已退出。") }
        guard let place = task.local.availableURL else { throw FileProblem("本机位置已离线。") }
        let directory = task.direction == .upload ? place.deletingLastPathComponent() : place
        let actual = try FileIdentity(directory, follow: true)
        guard actual.directory, actual.sameObject(as: task.localDirectory) else { throw FileProblem("本机目录已变更或磁盘已更换。") }
        return (directory, place)
    }

    private func checkedUploadSource(_ task: RemoteFileTask, at url: URL) throws -> FileIdentity {
        guard let current = try FileIdentity.existing(url), current.mode & 0o170000 == 0o100000 else {
            throw FileProblem("本机来源不存在或不是普通文件。")
        }
        if let previous = task.localSourceVersion, !previous.sameObject(as: current) {
            throw FileProblem("本机来源对象已被替换，请重新选择文件。")
        }
        return current
    }

    private func runLegacy(_ recorded: RemoteFileTask, mapping: RemoteMapping, flag: CancellationFlag) async throws {
        var task = recorded
        guard task.kind == .copy, task.remote.relative(to: mapping.remoteRoot) != nil,
              let connection = Library.shared.sshConnections.first(where: { $0.id == mapping.connectionID }), connection.permitsLegacySCP else {
            throw FileProblem("当前连接不允许旧 SCP 已知路径传输。")
        }
        let endpoint = try await Task.detached { try connection.resolve(cancel: flag) }.value
        guard endpoint.peer == task.connectionPeer else { throw FileProblem("实际 SSH 端点已变化，请重新排队。") }
        let password = try RemoteCredentials.shared.password(for: connection, endpoint: endpoint)
        let passphrase = RemoteCredentials.shared.passphrase(for: connection)
        let broker = try SSHAskPassBroker(endpoint: endpoint, password: password,
                                         keyPath: connection.identityFile?.path, keyPassphrase: passphrase)
        let options = try RemoteAuthentication.options(for: connection, endpoint: endpoint, broker: broker)
        defer { withExtendedLifetime(broker) {} }
        let local = try validatedLocal(task)
        guard let parent = task.remote.parent() else { throw FileProblem("请输入远程文件路径。") }
        let temporary = try parent.appending(task.temporaryName)
        let journaled = task
        if let digest = task.legacyDigest {
            let published = try await Task.detached {
                if journaled.direction == .upload, let destination = journaled.remoteDestination,
                   try !connection.checkLegacyPath(temporary, options: options, cancel: flag),
                   try connection.checkLegacyPath(destination, options: options, cancel: flag) {
                    let directory = try Self.temporaryLegacyDirectory()
                    defer { try? FileManager.default.removeItem(at: directory) }
                    let entry = directory.appendingPathComponent("published")
                    try connection.transferLegacySCP(local: entry, remote: destination, uploading: false, options: options, cancel: flag)
                    return try FileChecksum.sha256.compute(FileReference(entry), cancel: flag) == digest
                }
                if journaled.direction == .download, let destination = journaled.localDestination,
                   try FileIdentity.existing(destination) != nil {
                    return try FileChecksum.sha256.compute(FileReference(destination), cancel: flag) == digest
                }
                return false
            }.value
            if published {
                task.didPublish = true
                task.state = .completed
                task.reason = "已核对上次发布的文件"
                try update(task)
                return
            }
        }
        task.state = .transferring
        try update(task)
        if task.direction == .upload {
            let wanted = task.remote
            let optionsChoice: RemotePath
            let exists = try await Task.detached { try connection.checkLegacyPath(wanted, options: options, cancel: flag) }.value
            if exists {
                switch conflict(name: task.name, detail: wanted.absolute, allowReplacement: false) {
                case .skip: task.state = .skipped; try update(task); return
                case .cancel: throw CancellationError()
                case .replace: throw FileProblem("旧 SCP 不支持安全替换。")
                case .keepBoth:
                    optionsChoice = try await Task.detached {
                        for index in 2...10_000 {
                            let candidate = try parent.appending(Self.extraName(wanted.name, index: index))
                            if try !connection.checkLegacyPath(candidate, options: options, cancel: flag) { return candidate }
                        }
                        throw FileProblem("无法找到可用的副本名称。")
                    }.value
                }
            } else { optionsChoice = wanted }
            let expected = try checkedUploadSource(task, at: local.item)
            let hash = try await Task.detached {
                guard try FileIdentity(local.item) == expected else { throw FileProblem("本机来源已变化。") }
                let original = FileReference(local.item)
                let hash = try FileChecksum.sha256.compute(original, cancel: flag)
                let verification = try Self.temporaryLegacyDirectory()
                defer { try? FileManager.default.removeItem(at: verification) }
                let returned = verification.appendingPathComponent("returned-file")
                try connection.transferLegacySCP(local: local.item, remote: temporary, uploading: true, options: options, cancel: flag)
                try connection.transferLegacySCP(local: returned, remote: temporary, uploading: false, options: options, cancel: flag)
                guard try FileChecksum.sha256.compute(FileReference(returned), cancel: flag) == hash,
                      try FileChecksum.sha256.compute(original, cancel: flag) == hash,
                      try FileIdentity(local.item) == expected else {
                    throw FileProblem("旧 SCP 暂存文件与来源的校验结果不一致。")
                }
                return hash
            }.value
            task.remoteDestination = optionsChoice
            task.legacyDigest = hash
            try update(task)
            try verifyLegacyMapping(mapping, flag: flag)
            try await Task.detached {
                try connection.publishLegacyFile(temporary, as: optionsChoice, options: options, cancel: flag)
            }.value
        } else {
            guard let (target, replacing) = try chooseLocal(task, in: local.directory) else {
                task.state = .skipped
                try update(task)
                return
            }
            let verification = try Self.temporaryLegacyDirectory()
            defer { try? FileManager.default.removeItem(at: verification) }
            let first = verification.appendingPathComponent("download")
            let hash = try await Task.detached {
                let second = verification.appendingPathComponent("verify")
                for copy in [first, second] {
                    try connection.transferLegacySCP(local: copy, remote: journaled.remote, uploading: false, options: options, cancel: flag)
                }
                let hash = try FileChecksum.sha256.compute(FileReference(first), cancel: flag)
                guard hash == (try FileChecksum.sha256.compute(FileReference(second), cancel: flag)),
                      try FileIdentity(local.directory, follow: true).sameObject(as: journaled.localDirectory),
                      try FileIdentity.existing(target) == replacing else { throw FileProblem("下载校验失败或目标在预览后变化。") }
                return hash
            }.value
            task.localDestination = target
            task.legacyDigest = hash
            try update(task)
            _ = try validatedLocal(task)
            let localTarget = FileReference(location: task.local, follow: true)
            let volume = try VolumeReference(local.directory)
            try await Task.detached {
                try localTarget.verify(local.directory)
                let outcome = try FileOperations.transfer(first, to: local.directory, name: target.lastPathComponent, kind: .copy,
                    targetVolume: volume, cancel: flag, choice: replacing == nil ? nil : .replace,
                    expectedTarget: replacing, expectedSource: FileIdentity(first))
                guard case .finished = outcome else { throw FileProblem("旧 SCP 下载目标出现冲突。") }
            }.value
        }
        task.didPublish = true
        task.state = .completed
        task.reason = "旧 SCP 完整传输并核对内容"
        try update(task)
    }

    private func verifyLegacyMapping(_ mapping: RemoteMapping, flag: CancellationFlag) throws {
        try flag.check()
        guard Library.shared.remoteMappings.contains(mapping), mapping.enabled, !mapping.readOnly else {
            throw FileProblem("远程映射已改变。")
        }
    }

    nonisolated private static func temporaryLegacyDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SugarBarn-SCP-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func chooseRemote(_ item: RemoteFileTask, parent: RemotePath, server: SFTPClient,
                              flag: CancellationFlag) async throws -> (RemotePath, RemoteFileAttributes?)? {
        let target = try parent.appending(item.remote.name)
        let existing = try await Task.detached { try SFTPFileTransfer.remoteAttributes(target, on: server, cancel: flag) }.value
        guard let existing else { return (target, nil) }
        switch conflict(name: item.name, detail: target.absolute, allowReplacement: server.supportsAtomicReplacement && existing.regularFile) {
        case .skip: return nil
        case .cancel: throw CancellationError()
        case .replace: return (target, existing)
        case .keepBoth:
            return try await Task.detached {
                for index in 2...10_000 {
                    let candidate = try parent.appending(Self.extraName(target.name, index: index))
                    if try SFTPFileTransfer.remoteAttributes(candidate, on: server, cancel: flag) == nil { return (candidate, nil) }
                }
                throw FileProblem("无法找到可用的副本名称。")
            }.value
        }
    }

    private func chooseLocal(_ item: RemoteFileTask, in directory: URL, allowReplacement: Bool = true) throws -> (URL, FileIdentity?)? {
        let target = directory.appendingPathComponent(item.remote.name)
        guard let existing = try FileIdentity.existing(target) else { return (target, nil) }
        switch conflict(name: item.name, detail: target.path, allowReplacement: allowReplacement && !existing.directory && !existing.symbolicLink) {
        case .skip: return nil
        case .cancel: throw CancellationError()
        case .replace: return (target, existing)
        case .keepBoth:
            for index in 2...10_000 {
                let candidate = directory.appendingPathComponent(Self.extraName(target.lastPathComponent, index: index))
                if try FileIdentity.existing(candidate) == nil { return (candidate, nil) }
            }
            throw FileProblem("无法找到可用的副本名称。")
        }
    }

    nonisolated private static func extraName(_ name: String, index: Int) -> String {
        let value = name as NSString
        let suffix = value.pathExtension
        return value.deletingPathExtension + " " + String(index) + (suffix.isEmpty ? "" : "." + suffix)
    }

    private func conflict(name: String, detail: String, allowReplacement: Bool) -> ConflictChoice {
        let alert = NSAlert()
        alert.messageText = "存在同名项目"
        alert.informativeText = "来源 · \(name)\n目标 · \(detail)\n" +
            (allowReplacement ? "替换会覆盖原目标文件，无法撤销。" : "此目标可跳过或保留两份。")
        alert.addButton(withTitle: "保留两份")
        alert.addButton(withTitle: "跳过")
        if allowReplacement { alert.addButton(withTitle: "替换").hasDestructiveAction = true }
        alert.addButton(withTitle: "取消任务").keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .keepBoth
        case .alertSecondButtonReturn: return .skip
        case .alertThirdButtonReturn where allowReplacement: return .replace
        default: return .cancel
        }
    }

    private func showProgress(_ progress: TransferProgress<UInt64>, for id: UUID) {
        if activeID == id, let index = items.firstIndex(where: { $0.id == id }),
           items[index].state == .transferring, let bytes = progress.value {
            items[index].bytes = bytes
        }
    }

    private func update(_ task: RemoteFileTask) throws {
        guard let index = items.firstIndex(where: { $0.id == task.id }) else { return }
        var next = items
        next[index] = task
        try journal.save(next)
        items = next
    }
}
