import CryptoKit
import Darwin
import Foundation

public struct DirectorySync: Sendable {
    public enum Side: String, CaseIterable, Identifiable, Sendable {
        case left = "左侧", right = "右侧"
        public var id: Self { self }
        var other: Self { self == .left ? .right : .left }
    }

    public enum Mode: String, CaseIterable, Identifiable, Sendable {
        case mirrorRight = "镜像到右侧", mirrorLeft = "镜像到左侧", bidirectional = "双向同步"
        public var id: Self { self }
        var source: Side? {
            switch self {
            case .mirrorRight: .left
            case .mirrorLeft: .right
            case .bidirectional: nil
            }
        }
    }

    public struct Row: Identifiable, Sendable {
        public var id: String { path }
        public let path: String
        public let action: Action?
        public let issue: String?
        public let left: Version?
        public let right: Version?
        public let replacesType: Bool
        public let rightPath: String?
        public let replacesCaseVariant: Bool

        public func resolution(taking side: Side) -> Action {
            version(on: side) == nil ? .remove(side.other) : .copy(side)
        }

        public func version(on side: Side) -> Version? { side == .left ? left : right }

        public func path(on side: Side) -> String { side == .right ? rightPath ?? path : path }
    }

    public struct Version: Sendable {
        public let size: Int64
        public let modified: Date
        public let directory: Bool
        public let descendants: Int

        fileprivate init(_ entry: ComparisonEntry, descendants: Int) {
            size = entry.identity.size
            modified = Date(timeIntervalSince1970: Double(entry.identity.modifiedSeconds) + Double(entry.identity.modifiedNanos) / 1e9)
            directory = entry.isFolder
            self.descendants = descendants
        }
    }

    public enum Action: Equatable, Sendable {
        case copy(Side)
        case remove(Side)

        public var target: Side {
            switch self {
            case .copy(let source): source.other
            case .remove(let side): side
            }
        }

        public var title: String {
            switch self {
            case .copy(let source): "\(source.rawValue) → \(target.rawValue)"
            case .remove(let side): "从\(side.rawValue)移入废纸篓"
            }
        }
    }

    public struct Report: Sendable {
        public let completed: [String]
        public let failures: [String: String]
        public let cancelled: Bool
    }

    private struct Fingerprint: Codable, Equatable, Sendable {
        let mode: UInt16
        let content: Data?
        let resourceFork: Data?
        let verifiedFork: Bool?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.mode == rhs.mode && lhs.content == rhs.content && lhs.resourceFork == rhs.resourceFork
        }
    }

    private struct State: Codable, Equatable, Sendable {
        let updated: Date
        let entries: [String: Fingerprint]
    }

    private struct Roots {
        let left: URL
        let right: URL
        subscript(side: Side) -> URL { side == .left ? left : right }
    }

    private let comparison: DirectoryComparison
    private let leftVersions: [String: Fingerprint]
    private let rightVersions: [String: Fingerprint]
    private let state: State?
    private let stateFile: URL
    private let excludedPaths: Set<String>
    public let mode: Mode
    public let rows: [Row]
    public var lastSync: Date? { state?.updated }

    public static func preview(left: FileReference, right: FileReference, mode: Mode, history: URL,
                               cancel: CancellationFlag) throws -> Self {
        let roots = try resolve(left, right)
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let stateDirectory = history.resolvingSymlinksInPath()
        var excludedPaths: Set<String> = []
        for side in Side.allCases {
            let root = roots[side].pathComponents
            let storage = stateDirectory.pathComponents
            if root.starts(with: storage) { throw FileProblem("所选目录用于保存应用的同步记录。") }
            if storage.starts(with: root) { excludedPaths.insert(storage.dropFirst(root.count).joined(separator: "/")) }
        }
        let comparison = try DirectoryComparison.compare(left: left, right: right, verifyContents: false,
                                                         includePackageContents: true, excluding: excludedPaths, cancel: cancel)
        let stateFile = try stateURL(roots: roots, comparison: comparison, history: stateDirectory)
        let state = try loadState(stateFile)
        let leftVersions = try fingerprints(comparison.leftEntries, root: roots.left, cancel: cancel)
        let rightVersions = try fingerprints(comparison.rightEntries, root: roots.right, cancel: cancel)
        let original = state?.entries ?? [:]
        let leftChanges = changedTrees(leftVersions, since: original)
        let rightChanges = changedTrees(rightVersions, since: original)
        let leftCounts = descendantCounts(leftVersions.keys)
        let rightCounts = descendantCounts(rightVersions.keys)
        let (casePairs, collisions) = try caseVariants(left: comparison.leftEntries, right: comparison.rightEntries,
                                                       roots: roots, mirrorSource: mode.source)
        let pairByRight = Dictionary(uniqueKeysWithValues: casePairs.map { ($1, $0) })
        var rows: [Row] = []
        var replacedAncestors: Set<String> = []
        let paths = Set(leftVersions.keys).union(rightVersions.keys).subtracting(pairByRight.keys)
        for path in paths.sorted(by: parentFirst) {
            try cancel.check()
            let rightPath = casePairs[path] ?? path
            let a = leftVersions[path]
            let b = rightVersions[rightPath]
            let caseChange = rightPath != path
            guard (caseChange || a != b), !parents(of: path).contains(where: replacedAncestors.contains),
                  !parents(of: rightPath).contains(where: replacedAncestors.contains) else { continue }
            let leftItem = comparison.leftEntries[path]
            let rightItem = comparison.rightEntries[rightPath]
            let typeConflict = leftItem != nil && rightItem != nil && leftItem?.isFolder != rightItem?.isFolder
            let compareTrees = typeConflict || caseChange
            if compareTrees { replacedAncestors.formUnion([path, rightPath]) }
            let replacesCaseVariant = caseChange && Self.subtree(path, in: leftVersions) != Self.subtree(rightPath, in: rightVersions)
            let leftChanged = compareTrees ? leftChanges.contains(path) : a != original[path]
            let rightChanged = compareTrees ? rightChanges.contains(rightPath) : b != original[path]
            let winner: Side?
            if let source = mode.source {
                winner = source
            } else if let previous = original[path] ?? original[rightPath], previous.verifiedFork != true,
                      a?.resourceFork != nil || b?.resourceFork != nil {
                winner = nil
            } else if rightChanged, !leftChanged {
                winner = .right
            } else if leftChanged, !rightChanged {
                winner = .left
            } else {
                winner = nil
            }
            let change = winner.map { side -> Action in
                (side == .left ? a : b) == nil ? .remove(side.other) : .copy(side)
            }
            let uncommon = [leftItem, rightItem].compactMap { $0 }.contains {
                !$0.isFolder && !$0.isRegularFile && !$0.identity.symbolicLink
            }
            let blocked = collisions.contains(foldedPath(path)) || parents(of: path).contains { collisions.contains(foldedPath($0)) }
            let issue = blocked ? "另一侧卷无法同时保留这些大小写名称" : uncommon ? "此文件类型无法同步" : nil
            rows.append(Row(path: path, action: change, issue: issue,
                            left: leftItem.map { Version($0, descendants: leftCounts[path, default: 0]) },
                            right: rightItem.map { Version($0, descendants: rightCounts[rightPath, default: 0]) },
                            replacesType: typeConflict, rightPath: caseChange ? rightPath : nil,
                            replacesCaseVariant: replacesCaseVariant))
        }
        return Self(comparison: comparison, leftVersions: leftVersions, rightVersions: rightVersions,
                    state: state, stateFile: stateFile, excludedPaths: excludedPaths, mode: mode, rows: rows)
    }

    public func isDestructive(_ row: Row, action: Action) -> Bool {
        switch action {
        case .remove: true
        case .copy: row.replacesType || row.replacesCaseVariant
        }
    }

    public func apply(_ selected: [String: Action], confirmRemovals: Bool, cancel: CancellationFlag) throws -> Report {
        let roots = try Self.resolve(comparison.left, comparison.right)
        let chosen = rows.compactMap { row -> (row: Row, action: Action)? in
            guard let action = selected[row.path] else { return nil }
            return (row, action)
        }
        guard chosen.count == selected.count else { throw FileProblem("同步选择已变化，请重新预览。") }
        for (row, action) in chosen {
            guard row.issue == nil, row.action == nil
                    ? action == row.resolution(taking: .left) || action == row.resolution(taking: .right)
                    : action == row.action else { throw FileProblem("无效的同步选择 · \(row.path)") }
            guard confirmRemovals || !isDestructive(row, action: action) else {
                throw FileProblem("请确认同步预览中的删除项目。")
            }
            if case .copy = action, Self.parents(of: row.path).contains(where: { parent in
                if case .remove? = selected[parent] { return true }
                return false
            }) {
                throw FileProblem("不能删除上级目录并同时保留其子项 · \(row.path)")
            }
        }
        for side in Side.allCases {
            for child in entries(on: side).keys where selected[child] != .remove(side) {
                if let parent = Self.parents(of: child).first(where: { selected[$0] == .remove(side) }) {
                    throw FileProblem("删除目录前需勾选其全部子项 · \(parent)")
                }
            }
        }

        let lockDirectory = stateFile.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: lockDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lockURL = stateFile.appendingPathExtension("lock")
        let fd = lockURL.withUnsafeFileSystemRepresentation { open($0!, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600) }
        guard fd >= 0 else { throw posixError(errno, lockURL) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw FileProblem("此目录组合正在同步。") }
        guard try Self.loadState(stateFile) == state else { throw FileProblem("同步记录已更新，请重新预览。") }
        try validatePreview(roots, cancel: cancel)

        var failures: [String: String] = [:]
        var completed: [String] = []
        let deletes = chosen.filter { if case .remove = $0.action { true } else { false } }
        let replacements = chosen.filter { item in
            guard case .copy = item.action else { return false }
            return item.row.replacesType || item.row.replacesCaseVariant
        }
        let renamed = chosen.filter { $0.row.rightPath != nil && !isDestructive($0.row, action: $0.action) }
        let copied = chosen.filter { $0.row.rightPath == nil && !isDestructive($0.row, action: $0.action) }

        for side in Side.allCases {
            let entries = copied.filter { $0.action == .copy(side) }.compactMap { choice -> DirectoryDifference? in
                let path = choice.row.path
                let left = comparison.leftEntries[path]
                let right = comparison.rightEntries[path]
                let row = DirectoryDifference(path: path, kind: .content, left: left, right: right)
                if let issue = comparison.updateIssue(row, toRight: side == .left) {
                    failures[path] = issue
                    return nil
                }
                return row
            }
            let plan = DirectoryUpdatePlan(comparison: comparison, toRight: side == .left, entries: entries)
            for path in plan.paths where !cancel.isCancelled {
                do {
                    _ = try plan.apply(path: path, cancel: cancel)
                    completed.append(path)
                } catch is CancellationError { break }
                  catch { failures[path] = error.localizedDescription }
            }
        }

        for item in replacements where !cancel.isCancelled {
            do {
                try replace(item.row, source: item.action.target.other, roots: roots, cancel: cancel)
                completed.append(item.row.path)
            } catch is CancellationError { break }
              catch { failures[item.row.path] = error.localizedDescription }
        }

        for (row, action) in renamed where !cancel.isCancelled {
            do {
                let side = action.target
                try verifySubtree(row.path(on: side.other), on: side.other, roots: roots, cancel: cancel)
                try verifySubtree(row.path(on: side), on: side, roots: roots, cancel: cancel)
                try cancel.check()
                let sourceName = (row.path(on: side.other) as NSString).lastPathComponent
                let item = roots[side].appendingPathComponent(row.path(on: side))
                _ = try FileOperations.rename(item, name: sourceName, expected: entries(on: side)[row.path(on: side)]?.identity)
                completed.append(row.path)
            } catch is CancellationError { break }
              catch { failures[row.path] = error.localizedDescription }
        }

        for (row, action) in deletes.reversed() where !cancel.isCancelled {
            do {
                try remove(row.path, target: action.target, roots: roots)
                completed.append(row.path)
            } catch { failures[row.path] = error.localizedDescription }
        }

        let completedPaths = Set(completed)
        let removedPaths = completedPaths.intersection(deletes.map(\.row.path))
        do { try recordConvergedPaths(roots, completed: completedPaths, removed: removedPaths) }
        catch { failures["同步记录"] = error.localizedDescription }
        return Report(completed: completed, failures: failures, cancelled: cancel.isCancelled)
    }

    private func validatePreview(_ roots: Roots, cancel: CancellationFlag) throws {
        for side in Side.allCases {
            let snapshot = try DirectoryComparison.scan(roots[side], includePackageContents: true,
                                                        excluding: excludedPaths, cancel: cancel)
            let original = entries(on: side)
            let currentVersions = try Self.fingerprints(snapshot, root: roots[side], cancel: cancel)
            guard snapshot.mapValues(\.identity) == original.mapValues(\.identity),
                  currentVersions == versions(on: side) else {
                throw FileProblem("\(side.rawValue)目录在预览后发生变化，请重新预览。")
            }
        }
    }

    private func remove(_ path: String, target side: Side, roots: Roots) throws {
        let target = roots[side].appendingPathComponent(path)
        _ = try rootReference(side).resolve()
        _ = try rootReference(side.other).resolve()
        try verifyAncestors(path, on: side, roots: roots)
        // The chosen deletion must still be absent on the side where it originated.
        guard try Self.isAbsent(path, in: roots[side.other], exactSpelling: mode.source == side.other) else {
            throw FileProblem("另一侧重新出现该项目 · \(path)")
        }
        guard let expected = entries(on: side)[path] else { throw FileProblem("删除项目已变化 · \(path)") }
        let actual = try FileIdentity(target)
        if expected.isFolder {
            guard actual.sameObject(as: expected.identity), actual.directory,
                  try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty else {
                throw FileProblem("目录仍含项目，请先处理其内容 · \(path)")
            }
        } else if actual != expected.identity {
            throw FileProblem("删除项目已变化 · \(path)")
        }
        _ = try FileOperations.trash(target, expected: actual)
    }

    private func replace(_ row: Row, source side: Side, roots: Roots, cancel: CancellationFlag) throws {
        let path = row.path(on: side)
        let targetPath = row.path(on: side.other)
        let source = roots[side].appendingPathComponent(path)
        let target = roots[side.other].appendingPathComponent(targetPath)
        try verifySubtree(path, on: side, roots: roots, cancel: cancel)
        try verifySubtree(targetPath, on: side.other, roots: roots, cancel: cancel)
        try cancel.check()
        let trashed = try FileOperations.trash(target, expected: entries(on: side.other)[targetPath]?.identity)
        do {
            let directory = target.deletingLastPathComponent()
            let result = try FileOperations.transfer(source, to: directory, kind: .copy,
                targetVolume: VolumeReference(directory), cancel: cancel, expectedSource: entries(on: side)[path]?.identity)
            guard case .finished = result else { throw FileProblem("替换目标已发生变化 · \(path)") }
        } catch {
            // Restore the old target when its original name is still available.
            if (try? FileIdentity.existing(target)) == nil {
                do { _ = try FileOperations.restore(trashed) }
                catch { throw FileProblem("替换未完成，原项目保留在废纸篓 · \(trashed.current.path) · \(error.localizedDescription)") }
            }
            throw error
        }
    }

    private func verifySubtree(_ path: String, on side: Side, roots: Roots, cancel: CancellationFlag) throws {
        try verifyAncestors(path, on: side, roots: roots)
        let root = roots[side]
        let item = root.appendingPathComponent(path)
        let snapshot = Self.subtree(path, in: entries(on: side))
        guard let entry = snapshot[""], try FileIdentity(item) == entry.identity else {
            throw FileProblem("同步项目已变化 · \(path)")
        }
        if entry.isFolder {
            let available = try DirectoryComparison.scan(item, includePackageContents: true, cancel: cancel)
            guard available.mapValues(\.identity) == snapshot.filter({ !$0.key.isEmpty }).mapValues(\.identity) else {
                throw FileProblem("同步目录在预览后发生变化 · \(path)")
            }
        }
        for (relative, entry) in snapshot {
            let current = relative.isEmpty ? item : item.appendingPathComponent(relative)
            let key = relative.isEmpty ? path : path + "/" + relative
            guard try Self.fingerprint(current, identity: entry.identity, cancel: cancel) == versions(on: side)[key] else {
                throw FileProblem("同步项目已变化 · \(key)")
            }
        }
    }

    private func recordConvergedPaths(_ roots: Roots, completed: Set<String>, removed: Set<String>) throws {
        _ = try comparison.left.resolve()
        _ = try comparison.right.resolve()
        let flag = CancellationFlag()
        var versions = state?.entries ?? [:]
        let paths = Set(leftVersions.keys).union(rightVersions.keys).union(versions.keys)
        let affected = completed.union(completed.flatMap(Self.parents))
        let changedNames = Set(rows.filter { $0.rightPath != nil && completed.contains($0.path) }
            .flatMap { [$0.path, $0.path(on: .right)] })
        func renamedPath(_ path: String) -> Bool {
            changedNames.contains(path) || Self.parents(of: path).contains(where: changedNames.contains)
        }
        for path in paths where !renamedPath(path) {
            if removed.contains(path) {
                versions[path] = nil
            } else if leftVersions[path] == rightVersions[path] {
                versions[path] = leftVersions[path]
            } else if affected.contains(path) || Self.parents(of: path).contains(where: completed.contains) {
                let left = try Self.fingerprintIfPresent(path, in: roots.left, cancel: flag)
                let right = try Self.fingerprintIfPresent(path, in: roots.right, cancel: flag)
                if left == right { versions[path] = left }
            }
        }
        if !changedNames.isEmpty {
            let left = try DirectoryComparison.scan(roots.left, includePackageContents: true, excluding: excludedPaths, cancel: flag)
            let right = try DirectoryComparison.scan(roots.right, includePackageContents: true, excluding: excludedPaths, cancel: flag)
            let names = Set(left.keys).union(right.keys).union(versions.keys)
            for path in names where renamedPath(path) {
                let lhs = try left[path].map { try Self.fingerprint(roots.left.appendingPathComponent(path), identity: $0.identity, cancel: flag) }
                let rhs = try right[path].map { try Self.fingerprint(roots.right.appendingPathComponent(path), identity: $0.identity, cancel: flag) }
                if lhs == rhs { versions[path] = lhs }
            }
        }
        let record = State(updated: Date(), entries: versions)
        try JSONEncoder().encode(record).write(to: stateFile, options: .atomic)
    }

    private func verifyAncestors(_ path: String, on side: Side, roots: Roots) throws {
        _ = try rootReference(side).resolve()
        for parent in Self.parents(of: path) {
            guard let expected = entries(on: side)[parent],
                  try FileIdentity(roots[side].appendingPathComponent(parent)).sameObject(as: expected.identity) else {
                throw FileProblem("上级目录已变更 · \(parent)")
            }
        }
    }

    private func rootReference(_ side: Side) -> FileReference { side == .left ? comparison.left : comparison.right }
    private func entries(on side: Side) -> [String: ComparisonEntry] { side == .left ? comparison.leftEntries : comparison.rightEntries }
    private func versions(on side: Side) -> [String: Fingerprint] { side == .left ? leftVersions : rightVersions }

    private static func resolve(_ left: FileReference, _ right: FileReference) throws -> Roots {
        Roots(left: try left.resolve().resolvingSymlinksInPath(), right: try right.resolve().resolvingSymlinksInPath())
    }

    private static func stateURL(roots: Roots, comparison: DirectoryComparison, history: URL) throws -> URL {
        let values = try [(roots.left, comparison.left), (roots.right, comparison.right)].map { url, reference in
            let id = try FileIdentity(url)
            let volume = reference.location.volume?.uuid ?? String(id.device)
            return [volume, String(id.inode), String(id.birthSeconds), String(id.birthNanos), url.path]
        }.sorted { ($0.last ?? "") < ($1.last ?? "") }
        let data = try JSONEncoder().encode(values)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return history.appendingPathComponent(hash + ".json")
    }

    private static func loadState(_ file: URL) throws -> State? {
        do { return try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
    }

    private static func fingerprints(_ entries: [String: ComparisonEntry], root: URL,
                                     cancel: CancellationFlag) throws -> [String: Fingerprint] {
        try Dictionary(uniqueKeysWithValues: entries.map { path, entry in
            try cancel.check()
            return (path, try fingerprint(root.appendingPathComponent(path), identity: entry.identity, cancel: cancel))
        })
    }

    private static func foldedPath(_ path: String) -> String {
        path.folding(options: .caseInsensitive, locale: nil)
    }

    private static func caseVariants(left: [String: ComparisonEntry], right: [String: ComparisonEntry],
                                     roots: Roots, mirrorSource: Side?) throws -> ([String: String], Set<String>) {
        let key = URLResourceKey.volumeSupportsCaseSensitiveNamesKey
        let leftInsensitive = (try? roots.left.resourceValues(forKeys: [key]))?.volumeSupportsCaseSensitiveNames == false
        let rightInsensitive = (try? roots.right.resourceValues(forKeys: [key]))?.volumeSupportsCaseSensitiveNames == false
        guard leftInsensitive || rightInsensitive else { return ([:], []) }
        let byLeft = Dictionary(grouping: left.keys, by: foldedPath)
        let byRight = Dictionary(grouping: right.keys, by: foldedPath)
        let collisions = Set(byLeft.filter { mirrorSource != .right && rightInsensitive && $0.value.count > 1 }.keys)
            .union(byRight.filter { mirrorSource != .left && leftInsensitive && $0.value.count > 1 }.keys)
        var pairs: [String: String] = [:]
        for (key, names) in byLeft {
            guard names.count == 1, let lhs = names.first, let matches = byRight[key], matches.count == 1,
                  let rhs = matches.first, lhs != rhs,
                  (lhs as NSString).deletingLastPathComponent == (rhs as NSString).deletingLastPathComponent else { continue }
            let leftMatch = try leftInsensitive && FileIdentity.existing(roots.left.appendingPathComponent(rhs)) == left[lhs]?.identity
            let rightMatch = try rightInsensitive && FileIdentity.existing(roots.right.appendingPathComponent(lhs)) == right[rhs]?.identity
            if leftMatch || rightMatch { pairs[lhs] = rhs }
        }
        return (pairs, collisions)
    }

    private static func subtree<Value>(_ path: String, in entries: [String: Value]) -> [String: Value] {
        let prefix = path + "/"
        var result: [String: Value] = [:]
        result[""] = entries[path]
        for (key, value) in entries where key.hasPrefix(prefix) {
            result[String(key.dropFirst(prefix.count))] = value
        }
        return result
    }

    private static func changedTrees(_ current: [String: Fingerprint], since previous: [String: Fingerprint]) -> Set<String> {
        var changed: Set<String> = []
        for path in Set(current.keys).union(previous.keys) where current[path] != previous[path] {
            changed.insert(path)
            changed.formUnion(parents(of: path))
        }
        return changed
    }

    private static func descendantCounts(_ paths: Dictionary<String, Fingerprint>.Keys) -> [String: Int] {
        var counts: [String: Int] = [:]
        for path in paths {
            for parent in parents(of: path) { counts[parent, default: 0] += 1 }
        }
        return counts
    }

    private static func isAbsent(_ path: String, in root: URL, exactSpelling: Bool = false) throws -> Bool {
        let components = path.split(separator: "/")
        var item = root
        for (index, component) in components.enumerated() {
            item.appendPathComponent(String(component))
            guard let identity = try FileIdentity.existing(item) else { return true }
            if index < components.count - 1, !identity.directory { return true }
        }
        if exactSpelling {
            // A lookup on a case-insensitive volume can find another spelling of the name.
            for component in components.reversed() {
                item.deleteLastPathComponent()
                let names = try FileManager.default.contentsOfDirectory(atPath: item.path)
                if !names.contains(String(component)) { return true }
            }
        }
        return false
    }

    private static func fingerprintIfPresent(_ path: String, in root: URL, cancel: CancellationFlag) throws -> Fingerprint? {
        if try isAbsent(path, in: root) { return nil }
        let item = root.appendingPathComponent(path)
        return try fingerprint(item, identity: FileIdentity(item), cancel: cancel)
    }

    private static func fingerprint(_ url: URL, identity: FileIdentity, cancel: CancellationFlag) throws -> Fingerprint {
        var content: Data?
        var resourceFork: Data?
        let regular = identity.mode & UInt16(S_IFMT) == UInt16(S_IFREG)
        if identity.symbolicLink {
            content = Data(try FileManager.default.destinationOfSymbolicLink(atPath: url.path).utf8)
        } else if regular {
            content = try FileChecksum.sha256(url, expected: identity, cancel: cancel)
            resourceFork = try FileChecksum.resourceForkSHA256(url, expected: identity, cancel: cancel)
        }
        guard try FileIdentity(url) == identity else { throw FileProblem("读取内容期间项目已变化 · \(url.path)") }
        return Fingerprint(mode: identity.mode, content: content, resourceFork: resourceFork, verifiedFork: regular ? true : nil)
    }

    private static func parents(of path: String) -> [String] {
        var result: [String] = []
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty {
            result.append(parent)
            parent = (parent as NSString).deletingLastPathComponent
        }
        return result
    }

    private static func parentFirst(_ left: String, _ right: String) -> Bool {
        let depth = left.split(separator: "/").count
        let opposite = right.split(separator: "/").count
        return depth == opposite ? left < right : depth < opposite
    }
}
