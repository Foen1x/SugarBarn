import Foundation
import Observation
import FileCore

@Observable @MainActor
final class ChecksumBatch {
    struct Row: Identifiable {
        let id: Int
        let path: String
        var hash: String?
        var version: FileIdentity?
        var error: String?
    }

    typealias Digest = (digest: String, identity: FileIdentity)
    typealias Compute = @Sendable (FileChecksum, FileReference, CancellationFlag) throws -> Digest
    let files: [FileReference]
    private let compute: Compute
    private var cancellation = CancellationFlag()
    @ObservationIgnored private var subscription: DirectoryChanges.Subscription?
    private(set) var algorithm = FileChecksum.sha256
    private(set) var rows: [Row] = []
    private(set) var current: Int?
    private(set) var stopped = false
    var expected = "" { didSet { if files.count == 1 { validate(0) } } }
    var successes: Int { rows.count { $0.hash != nil } }
    var failures: Int { rows.count { $0.error != nil } }

    init(files: [FileReference], compute: @escaping Compute = { try $0.computeVersioned($1, cancel: $2) }) {
        self.files = files
        self.compute = compute
        subscription = DirectoryChanges.shared.subscribe { [weak self] change in
            guard let self else { return false }
            for row in self.rows where row.hash != nil {
                let url = self.files[row.id].location.url
                if change.manual || change.paths[url] != nil || change.roots.contains(url.deletingLastPathComponent()) {
                    self.validate(row.id)
                }
            }
            return true
        }
    }

    var verdict: String {
        if rows.first?.error != nil { return "读取失败或文件已变化，请重新计算" }
        let value = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return "待核对" }
        let length = algorithm == .sha256 ? 64 : 128
        guard value.utf8.count == length, value.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return "格式不正确，请输入 \(length) 个十六进制字符"
        }
        guard let hash = rows.first?.hash else { return "待核对" }
        return value.lowercased() == hash ? "一致" : "不一致"
    }

    func validate(_ i: Int) {
        guard rows.indices.contains(i), let version = rows[i].version else { return }
        if (try? FileIdentity(files[i].resolve())) != version {
            rows[i] = Row(id: i, path: rows[i].path, error: "文件已变化或不可用，请重新计算")
        }
    }

    func recheck() { for i in rows.indices { validate(i) } }

    func copyResults() -> String {
        recheck()
        return rows.compactMap { row in
            row.hash.map { hash in
                let path = row.path.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\n", with: "\\n")
                    .replacingOccurrences(of: "\r", with: "\\r")
                return (path == row.path ? "" : "\\") + hash + "  " + path
            }
        }.joined(separator: "\n")
    }

    func stop() {
        cancellation.cancel()
        current = nil
        stopped = true
    }

    func start(_ algorithm: FileChecksum, retry: Bool = false) {
        stop()
        if retry && self.algorithm == algorithm && rows.count == files.count {
            recheck()
            for i in rows.indices where rows[i].error != nil { rows[i].error = nil }
        } else {
            rows = files.enumerated().map { Row(id: $0.offset, path: $0.element.location.url.path) }
        }
        self.algorithm = algorithm
        stopped = false
        let flag = CancellationFlag()
        cancellation = flag
        let compute = compute
        let pending = rows.indices.filter { rows[$0].hash == nil }
        current = pending.first
        Task {
            for i in pending {
                guard !flag.isCancelled else { return }
                current = i
                let file = files[i]
                var row = Row(id: i, path: rows[i].path)
                do {
                    let value = try await Task.detached(priority: .userInitiated) {
                        try compute(algorithm, file, flag)
                    }.value
                    row.version = value.identity
                    row.hash = value.digest
                } catch { row.error = error.localizedDescription }
                guard !flag.isCancelled else { return }
                rows[i] = row
                validate(i)
            }
            if !flag.isCancelled { current = nil }
        }
    }
}
