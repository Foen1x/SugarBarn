import FileCore
import Foundation
import Observation

struct DiffEndpoint: Equatable, Sendable {
    enum Source: String { case left = "左窗格", right = "右窗格", manual = "手动选择" }
    let id = UUID()
    let file: FileReference
    let source: Source

    init(_ url: URL, source: Source) {
        file = FileReference(url, follow: true)
        self.source = source
    }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

struct DiffInput: Equatable, Sendable {
    var base: DiffEndpoint?
    var compared: DiffEndpoint?
    var selectedTool: URL?
    var textMode = false
    var systemTool: Bool { selectedTool == nil }
    var tool: URL { selectedTool ?? URL(fileURLWithPath: textMode ? "/usr/bin/diff" : "/usr/bin/opendiff") }

    func paths() throws -> [URL] {
        guard let base, let compared else { throw FileProblem("请选择基准与对照项目。") }
        let source = try base.file.resolve(), target = try compared.file.resolve()
        let first = try FileIdentity(source, follow: true), second = try FileIdentity(target, follow: true)
        guard !first.sameObject(as: second) else { throw FileProblem("基准与对照指向同一个项目。") }
        guard first.directory == second.directory else { throw FileProblem("文件与文件夹不能混合比较。") }
        return [source, target]
    }
}

@MainActor
@Observable
final class ExternalComparison {
    enum State: Equatable {
        case idle, running, finished(String), failed(String), stopped
    }
    typealias Execute = @MainActor (DiffInput, CancellationFlag) async throws -> Result
    enum Result { case output(String), launch([URL]) }

    private(set) var state: State = .idle
    var input: DiffInput { didSet { if input != oldValue { invalidate() } } }
    private var request = 0
    private var cancel: CancellationFlag?

    init(_ input: DiffInput) { self.input = input }

    func invalidate(stopped: Bool = false) {
        request += 1
        cancel?.cancel()
        cancel = nil
        state = stopped ? .stopped : .idle
    }

    @discardableResult
    func start(execute: @escaping Execute = ExternalComparison.prepare,
               launch: @escaping (URL, [URL]) throws -> Void = { try ExternalDiffTool.launch($0, compared: $1) },
               isCurrent: @escaping () -> Bool = { true }, opened: @escaping () -> Void = {}) -> Task<Void, Never> {
        invalidate()
        let generation = request
        let snapshot = input
        let flag = CancellationFlag()
        cancel = flag
        state = .running
        return Task {
            @MainActor func current() -> Bool {
                guard generation == request, snapshot == input, !flag.isCancelled else { return false }
                guard isCurrent() else { invalidate(); return false }
                return true
            }
            do {
                let result = try await execute(snapshot, flag)
                guard current() else { return }
                switch result {
                case .output(let text): state = .finished(text)
                case .launch(let urls):
                    // Serialize the final check and hand-off with changes to the sheet.
                    try launch(snapshot.tool, urls)
                    state = .finished("已启动外部比较工具")
                    opened()
                }
            } catch {
                if current() { state = .failed(error.localizedDescription) }
            }
        }
    }

    private nonisolated static func prepare(_ input: DiffInput, _ flag: CancellationFlag) async throws -> Result {
        try await Task.detached(priority: .userInitiated) {
            try flag.check()
            let urls = try input.paths()
            try flag.check()
            if !input.textMode { return Result.launch(urls) }
            return Result.output(try ExternalDiffTool.text(input.tool, compared: urls, systemDiff: input.systemTool, cancel: flag))
        }.value
    }
}
