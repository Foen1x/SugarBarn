import Foundation

public struct GitWorkingTree: Sendable {
    public struct Entry: Identifiable, Sendable {
        public var id: String { path + "\0" + String([index, workingTree]) }
        public let path: String
        public let previousPath: String?
        public let index: Character
        public let workingTree: Character
        public var isConflict: Bool { ["DD", "AU", "UD", "UA", "DU", "AA", "UU"].contains(String([index, workingTree])) }

        public var stagedDescription: String { Self.description(index) }
        public var workingDescription: String { Self.description(workingTree) }

        private static func description(_ char: Character) -> String {
            switch char {
            case "M": "修改"
            case "T": "类型变化"
            case "A": "新增"
            case "D": "删除"
            case "R": "重命名"
            case "C": "复制"
            case "U": "冲突"
            case "?": "未跟踪"
            case "!": "忽略"
            case " ": "—"
            default: String(char)
            }
        }
    }

    public let repository: URL
    public let scope: URL
    public let branch: String?
    public let entries: [Entry]

    public func filtered(path: String, conflictsOnly: Bool) -> [Entry] {
        entries.filter {
            (!conflictsOnly || $0.isConflict) && (path.isEmpty || $0.path.localizedCaseInsensitiveContains(path)
                || $0.previousPath?.localizedCaseInsensitiveContains(path) == true)
        }
    }

    public func destination(for entry: Entry) -> (url: URL, parent: Bool)? {
        let parts = entry.path.split(separator: "/")
        guard let name = parts.last, !entry.path.hasPrefix("/"),
              !parts.contains("."), !parts.contains("..") else { return nil }
        var parent = repository.standardizedFileURL
        guard (try? FileIdentity(parent).directory) == true else { return nil }
        // A directory from a previous status read may now be a link. A link
        // is selectable itself, but it must not redirect a deleted child.
        for component in parts.dropLast() {
            let child = parent.appendingPathComponent(String(component), isDirectory: false)
            guard (try? FileIdentity(child).directory) == true else { return (parent, true) }
            parent = child
        }
        let item = parent.appendingPathComponent(String(name), isDirectory: false)
        return (try? FileIdentity(item)) == nil ? (parent, true) : (item, false)
    }

    public static func read(_ directory: FileReference, cancel: CancellationFlag) throws -> Self {
        let scope = try directory.resolve().resolvingSymlinksInPath()
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["LC_ALL"] = "C"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        let executable = URL(fileURLWithPath: "/usr/bin/git")
        let options = ["--no-pager", "--no-optional-locks", "-c", "core.fsmonitor=false", "-C", scope.path]

        func command(_ arguments: [String]) throws -> Data {
            let result = try CommandExecution.run(executable, arguments: options + arguments, environment: environment,
                                                  timeout: 30, cancel: cancel)
            guard result.code == 0 else {
                let diagnostic = String(decoding: result.error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if diagnostic.contains("not a git repository") { throw FileProblem("当前目录不在 Git 工作树内。") }
                throw FileProblem(diagnostic.isEmpty ? "Git 退出状态 \(result.code)。" : diagnostic)
            }
            return result.output
        }

        let rootData = try command(["rev-parse", "--show-toplevel"])
        let pathData = rootData.last == 10 ? rootData.dropLast() : rootData[...]
        guard let root = String(bytes: pathData, encoding: .utf8), root.hasPrefix("/") else {
            throw FileProblem("无法读取 Git 工作树的位置。")
        }
        let repository = URL(fileURLWithPath: root, isDirectory: true)
        let status = try command(["status", "--porcelain=v1", "-z", "--branch", "--untracked-files=all", "--", "."])
        let parsed = try parse(status, cancel: cancel)
        _ = try directory.resolve()
        return Self(repository: repository, scope: scope, branch: parsed.branch, entries: parsed.entries)
    }

    static func parse(_ data: Data, cancel: CancellationFlag = CancellationFlag()) throws -> (branch: String?, entries: [Entry]) {
        let fields = data.split(separator: 0)
        var index = 0
        var branch: String?
        var entries: [Entry] = []
        func decode(_ field: Data.SubSequence) throws -> String {
            guard let text = String(bytes: field, encoding: .utf8) else { throw FileProblem("无法读取 Git 路径编码。") }
            return text
        }
        while index < fields.count {
            try cancel.check()
            let field = fields[index]
            index += 1
            if field.starts(with: [35, 35, 32]) {
                branch = try decode(field.dropFirst(3))
                continue
            }
            let state = Array(field.prefix(3))
            guard state.count == 3, state[2] == 32 else { throw FileProblem("无法解析 Git 状态。") }
            let staged = Character(UnicodeScalar(state[0]))
            let working = Character(UnicodeScalar(state[1]))
            let path = try decode(field.dropFirst(3))
            var previous: String?
            if ["R", "C"].contains(staged) || ["R", "C"].contains(working) {
                guard index < fields.count else { throw FileProblem("Git 重命名记录缺少原路径。") }
                previous = try decode(fields[index])
                index += 1
            }
            entries.append(Entry(path: path, previousPath: previous, index: staged, workingTree: working))
        }
        return (branch, entries)
    }
}
