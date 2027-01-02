import Darwin
import Foundation

public struct RenameRules: Equatable, Sendable {
    public var find = ""
    public var replacement = ""
    public var prefix = ""
    public var suffix = ""
    public var numberItems = false
    public var firstNumber = 1
    public var minimumDigits = 2
    public var keepExtension = true

    public init() {}

    fileprivate func proposal(for source: URL, isDirectory: Bool, index: Int) -> String? {
        let name = source.lastPathComponent as NSString
        let fileExtension = keepExtension && !isDirectory ? name.pathExtension : ""
        var stem = fileExtension.isEmpty ? name as String : name.deletingPathExtension
        if !find.isEmpty { stem = stem.replacingOccurrences(of: find, with: replacement, options: .literal) }
        stem = prefix + stem + suffix
        if numberItems {
            let (number, overflow) = firstNumber.addingReportingOverflow(index)
            guard !overflow, firstNumber >= 0, (1...12).contains(minimumDigits) else { return nil }
            let digits = String(number)
            stem += String(repeating: "0", count: max(0, minimumDigits - digits.count)) + digits
        }
        guard !stem.isEmpty else { return nil }
        return fileExtension.isEmpty ? stem : stem + "." + fileExtension
    }
}

public struct RenamePreviewRow: Identifiable, Sendable {
    public let source: URL
    public let newName: String
    public fileprivate(set) var issues: [String]
    public var id: String { source.path }
    public var changed: Bool { !source.lastPathComponent.utf8.elementsEqual(newName.utf8) }

    fileprivate let reference: FileReference
}

public struct BatchRenameResult: Sendable {
    public var undoRecords: [UndoRecord] = []
    public var failures: [String] = []

    public func resultingPaths(for sources: [URL]) -> Set<String> {
        Set(resultingURLs(for: sources).map(\.path))
    }

    public func resultingURLs(for sources: [URL]) -> [URL] {
        let names = Dictionary(undoRecords.map { ($0.original.path, $0.current.lastPathComponent) },
                               uniquingKeysWith: { _, last in last })
        return sources.map { source in
            var original = ""
            var components: [String] = []
            for component in source.pathComponents.dropFirst() {
                original += "/" + component
                components.append(names[original] ?? component)
            }
            return URL(fileURLWithPath: "/" + components.joined(separator: "/"), isDirectory: source.hasDirectoryPath)
        }
    }
}

public enum BatchRename {
    private struct NameKey: Hashable {
        let parent: String
        let name: String
    }

    public static func preview(_ references: [FileReference], rules: RenameRules) -> [RenamePreviewRow] {
        var keys: [NameKey: [Int]] = [:]
        var parents: [URL: (path: String, caseSensitive: Bool, nameLimit: Int)] = [:]
        var rows: [RenamePreviewRow] = []
        for (index, reference) in references.enumerated() {
            let source = reference.location.url
            let parent = source.deletingLastPathComponent()
            let isDirectory = (try? FileEntry(source))?.browsable == true
            let proposal = rules.proposal(for: source, isDirectory: isDirectory, index: index)
            var row = RenamePreviewRow(source: source, newName: proposal ?? "", issues: [], reference: reference)
            if parents[parent] == nil {
                let limit = parent.withUnsafeFileSystemRepresentation { pathconf($0!, _PC_NAME_MAX) }
                parents[parent] = (
                    parent.resolvingSymlinksInPath().path,
                    (try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames == true,
                    limit > 0 ? limit : Int(NAME_MAX)
                )
            }
            if let options = parents[parent],
               let proposal, (try? FileOperations.validatedName(proposal)) != nil,
               proposal.utf8.count <= options.nameLimit {
                let canonical = proposal.precomposedStringWithCanonicalMapping
                let name = options.caseSensitive ? canonical : canonical.folding(options: .caseInsensitive, locale: nil)
                keys[NameKey(parent: options.path, name: name), default: []].append(index)
                if row.changed {
                    do {
                        let resolved = try reference.resolve()
                        let destination = resolved.deletingLastPathComponent().appendingPathComponent(proposal)
                        if let existing = try FileIdentity.existing(destination) {
                            let sourceIdentity = try FileIdentity(resolved)
                            let isCaseChange = !options.caseSensitive &&
                                resolved.lastPathComponent.compare(proposal, options: [.caseInsensitive, .literal]) == .orderedSame
                            if !isCaseChange || !sourceIdentity.sameObject(as: existing) { row.issues.append("磁盘已有同名项目") }
                        }
                    } catch { row.issues.append(error.localizedDescription) }
                }
            } else { row.issues.append("名称无效或超出长度限制") }
            rows.append(row)
        }
        for indices in keys.values where indices.count > 1 {
            for index in indices { rows[index].issues.append("组内重名") }
        }
        return rows
    }

    public static func apply(_ rows: [RenamePreviewRow]) -> BatchRenameResult {
        var result = BatchRenameResult()
        let invalid = rows.filter { !$0.issues.isEmpty }
        guard invalid.isEmpty else {
            result.failures = invalid.map { "\($0.source.path) · \($0.issues.joined(separator: "、"))" }
            return result
        }
        // Rename descendants first so each selected item can still be reached at its previewed path.
        let pending = rows.filter(\.changed).sorted { $0.source.pathComponents.count > $1.source.pathComponents.count }
        for row in pending {
            do {
                let source = try row.reference.resolve()
                if let record = try FileOperations.rename(source, name: row.newName) {
                    result.undoRecords.append(record)
                }
            } catch {
                result.failures.append("\(row.source.path) · \(error.localizedDescription)")
            }
        }
        return result
    }
}
