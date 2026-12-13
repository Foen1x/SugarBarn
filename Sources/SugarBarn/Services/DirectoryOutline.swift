import FileCore
import Foundation

@MainActor
final class DirectoryOutline {
    private final class Branch {
        let url: URL
        var entries: [FileEntry] = []
        var read: Task<Void, Never>?
        var watcher: DirectoryEvents?

        init(_ url: URL) { self.url = url }
    }

    private var branches: [String: Branch] = [:]
    private var showHidden = false
    var didChange: (() -> Void)?
    var entries: [String: [FileEntry]] { branches.mapValues(\.entries) }

    func setExpanded(_ entry: FileEntry, expanded: Bool, showHidden: Bool) {
        if expanded {
            self.showHidden = showHidden
            guard branches[entry.id] == nil else { return }
            let branch = Branch(entry.url)
            branches[entry.id] = branch
            watch(branch)
            load(branch, reportError: true)
        } else {
            let prefix = entry.url.pathComponents
            for key in branches.keys.filter({ ($0 as NSString).pathComponents.starts(with: prefix) }) {
                branches.removeValue(forKey: key)?.read?.cancel()
            }
        }
        didChange?()
    }

    func reset() {
        suspend()
        branches.removeAll()
    }

    func suspend() {
        for branch in branches.values {
            branch.read?.cancel()
            branch.read = nil
            branch.watcher = nil
        }
    }

    func refresh(showHidden: Bool) {
        self.showHidden = showHidden
        for branch in branches.values {
            if branch.watcher == nil { watch(branch) }
            load(branch)
        }
    }

    private func watch(_ branch: Branch) {
        let path = branch.url.resolvingSymlinksInPath().path
        let depth = (path as NSString).pathComponents.count
        branch.watcher = DirectoryEvents(path: path, events: { [weak self, weak branch] paths in
            guard paths?.contains(where: { ($0 as NSString).pathComponents.count <= depth + 1 }) ?? true else { return }
            Task { @MainActor in
                guard let self, let branch, branch.watcher != nil, self.branches[branch.url.path] === branch else { return }
                self.load(branch)
            }
        })
    }

    private func load(_ branch: Branch, reportError: Bool = false) {
        branch.read?.cancel()
        let url = branch.url
        let hidden = showHidden
        branch.read = Task { [weak self, weak branch] in
            let cancel = CancellationFlag()
            let result = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) {
                    Result { try DirectoryReader.entries(in: url, showHidden: hidden, cancel: cancel, includeDetailMetadata: false) }
                }.value
            } onCancel: {
                cancel.cancel()
            }
            guard !Task.isCancelled, let self, let branch, self.branches[url.path] === branch else { return }
            branch.read = nil
            switch result {
            case .success(let entries):
                branch.entries = entries
            case .failure(let error):
                branch.entries = []
                if reportError { showError("无法展开目录", error.localizedDescription) }
            }
            self.didChange?()
        }
    }
}
