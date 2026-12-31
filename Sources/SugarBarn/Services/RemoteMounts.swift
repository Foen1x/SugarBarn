import AppKit
import Darwin
import FileCore
import Observation

struct RemoteMountConfiguration: Codable, Equatable, Sendable {
    var volumeName: String
    var mountPoint: URL?
    var automatically = false
}

struct SystemMountRecord: Equatable, Sendable {
    let path: String
    let source: String
    let kind: String
    let identity: String
    let readOnly: Bool

    var isFUSE: Bool { kind.lowercased().contains("fuse") }

    static func mounted() throws -> [Self] {
        for _ in 0..<4 {
            let count = getfsstat(nil, 0, MNT_NOWAIT)
            guard count >= 0 else { throw FileProblem("无法读取当前系统挂载。") }
            var records = Array(repeating: statfs(), count: Int(count) + 8)
            let length = Int32(MemoryLayout<statfs>.stride * records.count)
            let actual = records.withUnsafeMutableBufferPointer { getfsstat($0.baseAddress, length, MNT_NOWAIT) }
            guard actual >= 0 else { throw FileProblem("无法读取系统挂载列表。") }
            guard actual < records.count else { continue }
            return records.prefix(Int(actual)).map { record in
                Self(path: value(record.f_mntonname), source: value(record.f_mntfromname), kind: value(record.f_fstypename),
                     identity: "\(record.f_fsid.val.0):\(record.f_fsid.val.1)", readOnly: record.f_flags & UInt32(MNT_RDONLY) != 0)
            }
        }
        throw FileProblem("系统挂载列表正在变化，请重试。")
    }

    private static func value<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

struct RemoteMountTarget: Sendable {
    let directory: URL
    let marker: String
    let title: String
    let readOnly: Bool

    init(mapping: RemoteMapping) throws {
        guard let configuration = mapping.mount else { throw FileProblem("此映射仅在应用内使用。") }
        let title = configuration.volumeName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = try FileOperations.validatedName(title.isEmpty ? mapping.name : title)
        guard !self.title.contains(","), !self.title.contains(where: \.isNewline) else {
            throw FileProblem("卷名称不能包含逗号或换行。")
        }
        let defaultRoot = SugarBarnStorage.url(for: "Mounts", directoryHint: .isDirectory)
        let candidate = configuration.mountPoint ?? defaultRoot.appendingPathComponent(mapping.id.uuidString)
        directory = candidate.standardizedFileURL
        guard directory.isFileURL, directory.path != "/" else { throw FileProblem("请选择独立的挂载目录。") }
        marker = "Macosplorer-" + mapping.id.uuidString
        readOnly = mapping.readOnly
    }

    func validate(mounted: [SystemMountRecord], names: Set<String>) throws -> FileIdentity {
        let location = DirectoryEventRoot(directory)?.physical.path ?? directory.path
        guard !mounted.contains(where: { $0.path == location || $0.path == directory.path }) else {
            throw FileProblem("挂载点已被其他卷占用 · " + directory.path)
        }
        guard !names.contains(where: { $0.localizedCaseInsensitiveCompare(title) == .orderedSame }) else {
            throw FileProblem("已有同名系统卷 · " + title + "。请更换卷名。")
        }
        if let identity = try FileIdentity.existing(directory) {
            guard identity.directory, !identity.symbolicLink, FileManager.default.isWritableFile(atPath: directory.path),
                  try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
                throw FileProblem("请选择可写的空目录作为挂载点 · " + directory.path)
            }
        } else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        return try FileIdentity(directory)
    }

    func current(in records: [SystemMountRecord]) -> SystemMountRecord? {
        owned(in: records).flatMap { $0.readOnly == readOnly ? $0 : nil }
    }

    func owned(in records: [SystemMountRecord]) -> SystemMountRecord? {
        let candidates = records.filter { $0.source == marker && $0.isFUSE }
        if let direct = candidates.first(where: { $0.path == directory.path }) { return direct }
        guard !candidates.isEmpty else { return nil }
        let path = DirectoryEventRoot(directory)?.physical.path ?? directory.path
        return candidates.first { $0.path == path }
    }
}

struct SSHFSProvider: Sendable {
    let executable: URL?
    let extensionInstalled: Bool

    static var detected: Self {
        let candidates = ["/opt/homebrew/bin/sshfs", "/usr/local/bin/sshfs", "/usr/local/bin/sshfs-mac", "/opt/local/bin/sshfs"]
        let executable = candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
        let available = ["/Library/Filesystems/macfuse.fs", "/Library/Filesystems/osxfuse.fs"]
            .contains { FileManager.default.fileExists(atPath: $0) }
        return SSHFSProvider(executable: executable, extensionInstalled: available)
    }

    var title: String {
        if executable == nil { return "系统缺少 SSHFS" }
        if !extensionInstalled { return "系统缺少 macFUSE" }
        return "已检测到 SSHFS 和 macFUSE"
    }

    var available: Bool { executable != nil && extensionInstalled }

    static func validateVersion(_ output: String) throws {
        let prefix = "SSHFS version "
        guard let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(prefix) }),
              let version = line.dropFirst(prefix.count).split(whereSeparator: \.isWhitespace).first else {
            throw FileProblem("无法识别 SSHFS 版本，可继续在应用内访问。")
        }
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3, components.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let major = Int(components[0]), let minor = Int(components[1]),
              let patch = Int(components[2]), (major, minor, patch) >= (3, 7, 6) else {
            throw FileProblem("系统挂载需要 SSHFS 3.7.6 或更新版本处理远端链接，可继续在应用内访问。")
        }
    }

    static func mountFailure(_ output: String?) -> FileProblem {
        let diagnostic = output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if diagnostic.contains("mount_macfuse: the file system is not available") {
            return FileProblem("macFUSE 当前无法挂载。请在系统设置的「隐私与安全性」中核对扩展授权，并按系统提示重启。可继续在应用内访问。")
        }
        return FileProblem(diagnostic.isEmpty ? "系统未确认挂载，请检查挂载组件或系统许可。" : diagnostic)
    }
}

@MainActor
@Observable
final class RemoteMounts {
    enum Status: Equatable {
        case mounting, mounted(URL, SystemMountRecord), previousMount, failed(String), idle

        var label: String {
            switch self {
            case .mounting: "正在挂载"
            case .mounted: "已挂载"
            case .previousMount: "发现上次会话的系统卷，请先推出再挂载。"
            case .failed(let message): message
            case .idle: "未挂载"
            }
        }
    }

    private struct MountedPaths: Codable, Equatable {
        let configured: URL
        let actual: URL
    }

    static let shared = RemoteMounts(historyDefaults: .standard)
    private static let historyKey = "remoteMountPaths"
    private(set) var status: [UUID: Status] = [:]
    private(set) var provider: SSHFSProvider
    private(set) var releasing: Set<UUID> = []
    @ObservationIgnored private var releaseRoots: [UUID: URL] = [:]
    @ObservationIgnored private var jobs: [UUID: UUID] = [:]
    @ObservationIgnored private var reserved: [UUID: RemoteMountTarget] = [:]
    @ObservationIgnored private var launched: [UUID: SSHFSMountProcess] = [:]
    @ObservationIgnored private var mountedRoots: [UUID: MountedPaths]
    @ObservationIgnored private let historyDefaults: UserDefaults?
    @ObservationIgnored private let detectProvider: () -> SSHFSProvider
    @ObservationIgnored private let readMounts: () throws -> [SystemMountRecord]
    @ObservationIgnored private let sessionService: RemoteSessions?

    private var sessions: RemoteSessions { sessionService ?? .shared }

    init(readMounts: @escaping () throws -> [SystemMountRecord] = SystemMountRecord.mounted,
         detectProvider: @escaping () -> SSHFSProvider = { SSHFSProvider.detected }, sessions: RemoteSessions? = nil,
         historyDefaults: UserDefaults? = nil) {
        self.readMounts = readMounts
        self.detectProvider = detectProvider
        self.sessionService = sessions
        self.historyDefaults = historyDefaults
        mountedRoots = historyDefaults?.data(forKey: Self.historyKey).flatMap {
            try? JSONDecoder().decode([UUID: MountedPaths].self, from: $0)
        } ?? [:]
        provider = detectProvider()
    }

    func refresh(_ mappings: [RemoteMapping]) {
        provider = detectProvider()
        guard let mounts = try? readMounts() else { return }
        for mapping in mappings where jobs[mapping.id] == nil && !releasing.contains(mapping.id) {
            if let target = try? RemoteMountTarget(mapping: mapping), let record = target.owned(in: mounts) {
                remember(record, target: target, mapping: mapping.id)
                if let process = launched[mapping.id], process.available, record == process.record,
                   target.current(in: mounts) == record {
                    status[mapping.id] = .mounted(URL(fileURLWithPath: record.path, isDirectory: true), record)
                } else {
                    status[mapping.id] = .previousMount
                }
            } else if let process = launched.removeValue(forKey: mapping.id) {
                status[mapping.id] = .idle
                Task.detached { process.stop() }
            } else if status[mapping.id] == .previousMount {
                status[mapping.id] = .idle
            }
        }
    }

    func mount(_ mapping: RemoteMapping, transport: RemoteTransport? = nil) {
        guard mapping.enabled, jobs[mapping.id] == nil, !releasing.contains(mapping.id),
              Library.shared.remoteMappings.contains(mapping) else { return }
        refresh([mapping])
        if case .mounted = status[mapping.id] { return }
        guard let target = try? RemoteMountTarget(mapping: mapping) else { return }
        if canEject(mapping) { return }
        if reserved.values.contains(where: {
            $0.directory.resolvingSymlinksInPath().path == target.directory.resolvingSymlinksInPath().path
                || $0.title.localizedCaseInsensitiveCompare(target.title) == .orderedSame
        }) {
            status[mapping.id] = .failed("同名系统卷或挂载点已有请求，请在该请求结束后重试。")
            return
        }
        let provider = self.provider
        guard let executable = provider.executable, provider.available else {
            status[mapping.id] = .failed(provider.title + "，可继续在应用内访问")
            return
        }
        let attempt = UUID()
        jobs[mapping.id] = attempt
        reserved[mapping.id] = target
        status[mapping.id] = .mounting
        Task {
            defer { if jobs[mapping.id] == attempt { jobs[mapping.id] = nil; reserved[mapping.id] = nil } }
            do {
                let connection: RemoteTransport
                if let transport { connection = transport }
                else { connection = try await sessions.connect(mapping, reason: .explicit) }
                let process = try await Task.detached {
                    try SSHFSMountProcess(executable: executable, mapping: mapping, target: target,
                                           connection: connection)
                }.value
                remember(process.record, target: target, mapping: mapping.id)
                launched[mapping.id] = process
                guard jobs[mapping.id] == attempt, Library.shared.remoteMappings.contains(mapping),
                      sessions.mountTransport(for: mapping)?.client === connection.client else {
                    try await Task.detached { try process.unmount() }.value
                    launched[mapping.id] = nil
                    throw FileProblem("挂载期间远程连接已改变，请重新挂载。")
                }
                status[mapping.id] = .mounted(URL(fileURLWithPath: process.record.path, isDirectory: true), process.record)
            } catch {
                status[mapping.id] = .failed(error.localizedDescription)
            }
        }
    }

    func release(_ mapping: RemoteMapping,
                 confirm: ((NSAlert) -> NSApplication.ModalResponse)? = nil,
                 then completion: @escaping () -> Void = {}) {
        guard !releasing.contains(mapping.id), Library.shared.remoteMappings.contains(mapping) else { return }
        guard jobs[mapping.id] == nil else {
            showError("正在挂载", "挂载完成后可以断开或推出。")
            return
        }
        let record: SystemMountRecord?
        do {
            record = try ownedRecord(mapping)
        } catch {
            showError("无法核对系统卷", error.localizedDescription)
            return
        }
        let url = record.map { URL(fileURLWithPath: $0.path, isDirectory: true) }
        let root = url ?? previousRoot(for: mapping)
        let transfers = RemoteTransfers.shared
        let operations = OperationCenter.shared
        func active() -> ([RemoteFileTask], [TransferJob]) {
            (transfers.activeTasks(in: mapping.id, at: root), root.map { operations.activeTransfers(at: $0) } ?? [])
        }
        releasing.insert(mapping.id)
        releaseRoots[mapping.id] = root
        let (remote, local) = active()
        if !remote.isEmpty || !local.isEmpty {
            let resumeQueue = (!remote.isEmpty && transfers.paused) || (!local.isEmpty && operations.pauseRequested)
            let alert = NSAlert()
            alert.messageText = "「\(mapping.name)」有活动传输"
            alert.informativeText = (remote.map { $0.title + " · " + $0.name }
                + local.map { $0.title + " · " + $0.target.name }).joined(separator: "\n")
            alert.addButton(withTitle: resumeQueue ? "继续队列，任务完成后断开" : "任务完成后断开")
            alert.addButton(withTitle: "停止未完成任务并断开").hasDestructiveAction = true
            alert.addButton(withTitle: "继续连接").keyEquivalent = "\u{1b}"
            switch confirm?(alert) ?? alert.runModal() {
            case .alertFirstButtonReturn:
                if resumeQueue {
                    operations.setPaused(false)
                    transfers.setPaused(false)
                }
            case .alertSecondButtonReturn:
                remote.forEach { transfers.cancel($0.id) }
                local.forEach { operations.cancel($0) }
            default:
                releasing.remove(mapping.id)
                releaseRoots[mapping.id] = nil
                return
            }
        }
        Task {
            defer {
                releasing.remove(mapping.id)
                releaseRoots[mapping.id] = nil
            }
            do {
                while true {
                    let (remote, local) = active()
                    if remote.isEmpty && local.isEmpty { break }
                    try await Task.sleep(for: .milliseconds(200))
                }
                if let url, let record {
                    try await Task.detached {
                        let actual = try SystemMountRecord.mounted()
                        if !actual.contains(record), !actual.contains(where: { $0.path == record.path }) { return }
                        try SSHFSMountProcess.unmount(url, expected: record)
                    }.value
                }
                if let process = launched.removeValue(forKey: mapping.id) { Task.detached { process.stop() } }
                status[mapping.id] = .idle
                sessions.disconnect(mapping)
                completion()
            } catch {
                showError("无法推出卷", error.localizedDescription)
            }
        }
    }

    private func ownedRecord(_ mapping: RemoteMapping) throws -> SystemMountRecord? {
        guard let target = try? RemoteMountTarget(mapping: mapping) else { return nil }
        return target.owned(in: try readMounts())
    }

    private func remember(_ record: SystemMountRecord, target: RemoteMountTarget, mapping: UUID) {
        let paths = MountedPaths(configured: target.directory, actual: URL(fileURLWithPath: record.path, isDirectory: true))
        guard mountedRoots[mapping] != paths else { return }
        mountedRoots[mapping] = paths
        saveMountHistory()
    }

    func forgetMounts(_ mappings: Set<UUID>) {
        let count = mountedRoots.count
        for id in mappings { mountedRoots.removeValue(forKey: id) }
        if mountedRoots.count != count { saveMountHistory() }
    }

    private func saveMountHistory() {
        guard let historyDefaults, let data = try? JSONEncoder().encode(mountedRoots) else { return }
        historyDefaults.set(data, forKey: Self.historyKey)
    }

    private func previousRoot(for mapping: RemoteMapping) -> URL? {
        guard let previous = mountedRoots[mapping.id], let target = try? RemoteMountTarget(mapping: mapping),
              previous.configured == target.directory else { return nil }
        return previous.actual
    }

    func displayStatus(for mapping: RemoteMapping) -> Status {
        guard let current = status[mapping.id] else { return .idle }
        if case .mounted = current, !releasing.contains(mapping.id), verifiedLocation(mapping) == nil {
            return .failed("系统卷不可用，等待重新连接")
        }
        return current
    }
    func editIssue(_ mapping: RemoteMapping) -> String? {
        if releasing.contains(mapping.id) || jobs[mapping.id] != nil { return "请等当前连接或挂载操作结束。" }
        do {
            if try ownedRecord(mapping) != nil { return "请先推出「\(mapping.name)」的系统卷。" }
        } catch { return error.localizedDescription }
        return nil
    }

    func canEject(_ mapping: RemoteMapping) -> Bool {
        !releasing.contains(mapping.id) && jobs[mapping.id] == nil && (try? ownedRecord(mapping)) != nil
    }

    func mountIssue(_ mapping: RemoteMapping) -> String? {
        if !mapping.enabled { return "映射已停用" }
        if releasing.contains(mapping.id) { return "正在推出或断开" }
        if jobs[mapping.id] != nil { return "正在挂载" }
        if !provider.available { return provider.title }
        return nil
    }

    func verifiedLocation(_ mapping: RemoteMapping) -> URL? {
        guard !releasing.contains(mapping.id) else { return nil }
        return mountedLocation(mapping)
    }

    private func mountedLocation(_ mapping: RemoteMapping) -> URL? {
        guard let current = Library.shared.remoteMappings.first(where: { $0.id == mapping.id }),
              current == mapping, let target = try? RemoteMountTarget(mapping: current),
              let process = launched[mapping.id], process.available,
              case .mounted(let url, let expected) = status[mapping.id],
              let session = sessions.mountTransport(for: mapping),
              session.endpoint.peer == process.peer, session.configuration == process.configuration,
              let records = try? readMounts(), target.current(in: records) == expected else { return nil }
        return url
    }

    func withLocation(_ mapping: RemoteMapping, perform: (URL) -> Void) {
        guard let url = verifiedLocation(mapping) else {
            showError("系统卷不可用", "请重新挂载「\(mapping.name)」。")
            return
        }
        perform(url)
    }

    func openInFinder(_ mapping: RemoteMapping) {
        withLocation(mapping) { url in
            if !NSWorkspace.shared.open(url) { showError("访达无法打开系统卷", url.path) }
        }
    }

    func copyItemPaths(_ paths: [RemotePath], mapping: RemoteMapping, copy: ([URL]) -> Void) {
        withLocation(mapping) { root in
            let urls = paths.compactMap { path -> URL? in
                guard let components = path.relative(to: mapping.remoteRoot) else { return nil }
                return components.reduce(root) { $0.appendingPathComponent($1) }
            }
            let components = root.resolvingSymlinksInPath().pathComponents
            guard urls.count == paths.count,
                  urls.allSatisfy({ $0.resolvingSymlinksInPath().pathComponents.starts(with: components) }) else {
                showError("此路径位于系统卷之外", mapping.remoteRoot.absolute)
                return
            }
            copy(urls)
        }
    }

    func isReleasing(_ path: URL) -> Bool {
        releaseRoots.values.contains { root in
            Self.contains(path, in: root)
        }
    }

    func isUnverifiedMountDestination(_ path: URL) -> Bool {
        if reserved.values.contains(where: { Self.contains(path, in: $0.directory) }) { return true }
        let matching = Library.shared.remoteMappings.filter { mapping in
            guard let target = try? RemoteMountTarget(mapping: mapping) else { return false }
            if let previous = previousRoot(for: mapping),
               Self.contains(path, in: previous) || Self.contains(path, in: target.directory) { return true }
            guard Self.contains(path, in: target.directory) else { return false }
            return (try? ownedRecord(mapping)) != nil
        }
        return !matching.isEmpty && !matching.contains { mountedLocation($0) != nil }
    }

    static func contains(_ path: URL, in root: URL) -> Bool {
        let location = path.standardizedFileURL
        let directory = root.standardizedFileURL
        return location.pathComponents.starts(with: directory.pathComponents) ||
            resolvedComponents(of: location).starts(with: resolvedComponents(of: directory))
    }

    private static func resolvedComponents(of location: URL) -> [String] {
        var ancestor = location
        var suffix: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path) {
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path, !ancestor.lastPathComponent.isEmpty else { break }
            suffix.append(ancestor.lastPathComponent)
            ancestor = parent
        }
        return ancestor.resolvingSymlinksInPath().pathComponents + suffix.reversed()
    }
}

final class SSHFSMountProcess: @unchecked Sendable {
    private let directory: URL
    private let process: Process
    private let connection: RemoteTransport
    let record: SystemMountRecord
    var available: Bool { process.isRunning }
    var configuration: SSHConnection { connection.configuration }
    var peer: SSHPeer { connection.endpoint.peer }

    init(executable: URL, mapping: RemoteMapping, target: RemoteMountTarget, connection: RemoteTransport) throws {
        self.connection = connection
        let options = connection.launchOptions
        let native = FileManager.default
        directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("SugarBarn-mount-\(UUID().uuidString)")
        try native.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        process = Process()
        do {
            let mounted = try SystemMountRecord.mounted()
            let names = Self.volumeNames()
            let identity = try target.validate(mounted: mounted, names: names)
            let environment = connection.configuration.launchEnvironment(options)
            let version = try CommandExecution.run(executable, arguments: ["--version"], environment: environment,
                                                   timeout: 8, cancel: CancellationFlag())
            guard version.code == 0 else {
                throw FileProblem("无法启动 SSHFS 检查挂载能力，可继续在应用内访问。")
            }
            try SSHFSProvider.validateVersion(String(decoding: version.output + version.error, as: UTF8.self))
            let file = directory.appendingPathComponent("ssh")
            let command = ["/usr/bin/ssh"] + (try connection.configuration.sftpArguments(options: options))
            let bridge = "#!/bin/sh\nexec " + command.map(ShellArgument.quote).joined(separator: " ") + "\n"
            try Data(bridge.utf8).write(to: file)
            try native.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            let log = try FileOperations.create(in: directory, name: "diagnostics", isDirectory: false)
            let diagnostics = try FileHandle(forWritingTo: log)
            defer { try? diagnostics.close() }
            process.executableURL = executable
            let endpoint = connection.endpoint
            let host = endpoint.host.contains(":") ? "[\(endpoint.host)]" : endpoint.host
            var mountArguments = [
                "-f", endpoint.account + "@" + host + ":" + mapping.remoteRoot.absolute, target.directory.path,
                "-o", "ssh_command=" + file.path, "-o", "volname=" + target.title, "-o", "fsname=" + target.marker,
                "-o", "sshfs_sync", "-o", "contain_symlinks"
            ]
            if mapping.readOnly { mountArguments += ["-o", "ro"] }
            process.arguments = mountArguments
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = diagnostics
            guard try target.validate(mounted: SystemMountRecord.mounted(), names: Self.volumeNames()) == identity else {
                throw FileProblem("挂载点在准备期间变化，请重试。")
            }
            try process.run()
            let expiration = Date().addingTimeInterval(20)
            var found: SystemMountRecord?
            while process.isRunning, Date() < expiration {
                if let mounted = target.current(in: try SystemMountRecord.mounted()) { found = mounted; break }
                Thread.sleep(forTimeInterval: 0.15)
            }
            guard let found else {
                throw SSHFSProvider.mountFailure(try? String(contentsOf: log, encoding: .utf8))
            }
            let root = URL(fileURLWithPath: found.path, isDirectory: true)
            let check = try CommandExecution.run(URL(fileURLWithPath: "/usr/bin/stat"),
                arguments: ["-f", "%i", root.path + "/."], environment: process.environment ?? [:],
                timeout: 8, cancel: CancellationFlag())
            guard check.code == 0, process.isRunning, try SystemMountRecord.mounted().contains(found) else {
                throw FileProblem("SSHFS 未能读取远程根目录。请核对路径和服务器访问权限。")
            }
            record = found
        } catch {
            if let mounts = try? SystemMountRecord.mounted(), let found = target.owned(in: mounts) {
                try? Self.unmount(URL(fileURLWithPath: found.path, isDirectory: true), expected: found)
            }
            if process.isRunning { process.terminate() }
            try? native.removeItem(at: directory)
            throw error
        }
    }

    private static func volumeNames() -> Set<String> {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey], options: []) ?? []
        return Set(volumes.compactMap { (try? $0.resourceValues(forKeys: [.volumeNameKey]))?.volumeName })
    }

    func unmount() throws {
        try Self.unmount(URL(fileURLWithPath: record.path, isDirectory: true), expected: record)
        stop()
    }

    func stop() {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: directory)
    }

    static func unmount(_ path: URL, expected: SystemMountRecord) throws {
        let actual = try SystemMountRecord.mounted()
        guard actual.contains(expected), expected.isFUSE, expected.path == path.path else {
            throw FileProblem("系统卷已退出或挂载点被其他卷占用。")
        }
        let result = path.withUnsafeFileSystemRepresentation { Darwin.unmount($0!, 0) }
        guard result == 0 else {
            let message = String(cString: strerror(errno))
            throw FileProblem("请关闭正在使用此卷的访达、终端或编辑器窗口后重试。\n" + message)
        }
        guard try !SystemMountRecord.mounted().contains(expected) else {
            throw FileProblem("系统仍报告该卷已挂载，请重试。")
        }
    }
}
