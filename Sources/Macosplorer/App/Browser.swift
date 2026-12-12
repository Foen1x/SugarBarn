import AppKit
import FileCore
import Observation
import SwiftUI

@MainActor
@Observable
final class BrowserTab: Identifiable {
    let id = UUID()
    let left: Pane
    var right: Pane?
    var onRight = false
    var split = false

    init(_ location: LocationReference?, hidden: Bool) {
        left = Pane(location: location, showHidden: hidden)
    }

    var active: Pane { onRight && split ? right ?? left : left }
    var opposite: Pane? { split ? (onRight ? left : right) : nil }
    var label: String { left.title }
}

enum BottomPanel { case stack, terminal }
enum TextFocus: Hashable { case address, search }
enum FocusTarget { case files, address, search, sidebar, terminal }

@MainActor
@Observable
final class Browser {
    let library = Library.shared
    let operations = OperationCenter.shared
    var tabs: [BrowserTab] = []
    var activeID = UUID()
    var workspaceID: UUID?
    var workspaceModules = WorkspaceModuleLayout.productDefault
    var hiddenWorkspaceModules: Set<WorkspaceModule> = []
    var editingWorkspaceModules = false
    var showingWorkspaces = false
    var resourceLibraryDraft: ResourceLibraryEdit?
    var bottom: BottomPanel?
    var showingTasks = false
    var showingActionSearch = false
    var showingConditionalSelection = false
    var searchedActionID: String?
    var menuEditor: MenuEditorRequest?
    var showingToolbarEditor = false
    var focusTarget: FocusTarget = .files
    var focusRevision = 0
    var terminalSessions: [FileTerminal] = []
    private var terminalID: UUID?
    var terminal: FileTerminal? { terminalSessions.first { $0.id == terminalID } }
    var sidebarFocus = 0
    var info: FileEntry?
    var showingInspector = false
    var permissionRequest: PermissionRequest?
    var comparisonRequest: ComparisonRequest?
    var syncRequest: ComparisonRequest?
    var diskSurveyRequest: DiskSurveyRequest?
    var developerToolRequest: DeveloperToolRequest?
    var remotePairingRequest: RemotePairingRequest?
    var legacySCPRequest: RemoteMapping?
    var remoteActionPreview: RemoteAction?
    var showingRemoteActions = false
    var remoteActionQueued = false
    var archiveRequest: ArchiveRequest?
    var batchRename: BatchRenameRequest?
    var advancedSearchRequest: AdvancedSearchRequest?
    var dragMessage: String?
    @ObservationIgnored private var preview: FilePreview?

    init() {
        if library.settings.startup == .workspace, let snapshot = library.workspace {
            restoreWorkspace(currentNamedLayout(in: snapshot))
        }
        if tabs.isEmpty {
            let initial = library.settings.startup == .home ? nil : library.settings.startupFolder ?? defaultLocation
            let tab = BrowserTab(initial, hidden: library.settings.hidden)
            tabs = [tab]
            activeID = tab.id
        } else if !tabs.contains(where: { $0.id == activeID }) {
            activeID = tabs[0].id
        }
    }

    var defaultLocation: LocationReference { LocationReference(FileManager.default.homeDirectoryForCurrentUser) }
    var tab: BrowserTab { tabs.first { $0.id == activeID } ?? tabs[0] }
    var pane: Pane { tab.active }
    var other: Pane? { tab.opposite }
    var settings: Preferences { library.settings }

    func saveWorkspace() {
        library.workspace = currentNamedLayout(in: workspaceSnapshot())
    }

    func openTab(_ location: LocationReference?, activate: Bool = true) {
        let tab = BrowserTab(location, hidden: settings.hidden)
        tabs.append(tab)
        if activate { activateTab(tab) } else { saveWorkspace() }
    }

    func newTab() {
        if let remote = pane.remoteLocation {
            openTab(nil)
            navigateRemote(remote)
            return
        }
        let library = pane.resourceLibrary
        openTab(library == nil ? pane.location : nil)
        if let library { openResourceLibrary(library) }
    }

    func activateTab(_ target: BrowserTab) {
        activeID = target.id
        focus(.files)
        saveWorkspace()
    }

    func cycleTab(_ delta: Int) {
        let index = tabs.firstIndex { $0.id == activeID } ?? 0
        activateTab(tabs[(index + delta + tabs.count) % tabs.count])
    }

    func closeTab(_ target: BrowserTab) {
        guard let index = tabs.firstIndex(where: { $0.id == target.id }) else { return }
        if tabs.count == 1 {
            let replacement = BrowserTab(defaultLocation, hidden: settings.hidden)
            tabs = [replacement]
            activateTab(replacement)
            return
        }
        tabs.remove(at: index)
        if activeID == target.id { activateTab(tabs[min(index, tabs.count - 1)]) }
        else { saveWorkspace() }
    }

    func toggleSplit() {
        if tab.split {
            if tab.onRight {
                if let remote = tab.right?.remoteLocation { tab.left.navigate(remote: remote) }
                else if let id = tab.right?.resourceLibraryID { tab.left.navigate(toLibrary: id) }
                else { tab.left.navigate(tab.right?.location) }
            }
            tab.split = false
            tab.onRight = false
        } else {
            tab.right = Pane(location: tab.left.location, showHidden: settings.hidden)
            if let id = tab.left.resourceLibraryID { tab.right?.navigate(toLibrary: id) }
            if let remote = tab.left.remoteLocation { tab.right?.navigate(remote: remote) }
            tab.onRight = false
            tab.split = true
        }
        focus(.files)
        saveWorkspace()
    }

    func activate(_ pane: Pane) {
        guard tab.split else { return }
        let right = tab.right?.id == pane.id
        if tab.onRight != right {
            tab.onRight = right
            saveWorkspace()
        }
    }

    func switchPane() {
        guard tab.split else { return }
        tab.onRight.toggle()
        focus(.files)
        saveWorkspace()
    }

    func focus(_ target: FocusTarget) {
        focusTarget = target
        focusRevision += 1
        switch target {
        case .files: pane.focusRequest += 1
        case .sidebar: sidebarFocus += 1
        case .terminal: terminal?.requestFocus()
        case .address, .search: break
        }
    }

    func navigate(_ location: LocationReference?, in pane: Pane? = nil, selecting: Set<String> = [], focusFiles: Bool = true) {
        let target = pane ?? self.pane
        target.navigate(location, selecting: selecting)
        if focusFiles { focus(.files) }
        saveWorkspace()
    }

    func go(_ url: URL, focusFiles: Bool = true) {
        navigate(LocationReference(url), focusFiles: focusFiles)
    }

    func goHistory(_ index: Int, pane: Pane? = nil) {
        (pane ?? self.pane).jump(index)
        focus(.files)
        saveWorkspace()
    }

    func goUp() {
        pane.up()
        focus(.files)
        saveWorkspace()
    }

    var canGoUp: Bool {
        if let remote = pane.remoteLocation { return remote.path.parent() != nil }
        return pane.directory.map { $0.path != "/" } == true
    }

    func refreshAll() {
        for tab in tabs {
            tab.left.reload()
            tab.right?.reload()
        }
    }

    func refreshVolumes() {
        for tab in tabs {
            tab.left.refreshVolumes()
            tab.right?.refreshVolumes()
        }
    }

    func updateHidden() {
        for tab in tabs {
            tab.left.setHidden(settings.hidden)
            tab.right?.setHidden(settings.hidden)
        }
    }

    func openAddress(_ input: String) -> Bool {
        if handleRemoteAddress(input) { return true }
        let expanded = (input.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { showError("无法打开路径", "请输入绝对路径或以 ~/ 开头的路径。"); return false }
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        do {
            let entry = try FileEntry(url)
            _ = try FileIdentity(url)
            if entry.browsable { go(url) } else { open([entry]) }
            return true
        } catch {
            showError("无法打开路径", "\(url.path)\n\(error.localizedDescription)")
            return false
        }
    }

    func open(_ entries: [FileEntry]) {
        guard check(entries) else { return }
        for (index, entry) in entries.enumerated() {
            if entry.browsable {
                if index == 0 { go(entry.url) } else { openTab(LocationReference(entry.url), activate: false) }
            } else if NSWorkspace.shared.open(entry.url) {
                library.recordOpened(entry.url)
            } else {
                showError("无法打开文件", entry.url.path)
            }
        }
    }

    func openLocation(_ reference: LocationReference) {
        if reference.volume?.smbURL != nil {
            // The directory listing checks connectivity off the main thread.
            navigate(reference)
            return
        }
        guard let url = reference.availableURL else {
            library.refreshVolumes()
            showError("位置离线", "请重新连接「\(reference.volume?.name ?? reference.name)」。\n\(reference.url.path)")
            return
        }
        if let entry = try? FileEntry(url), (try? FileIdentity(url)) != nil { open([entry]) }
        else { showError("无法打开位置", url.path) }
    }

    func openWith(_ entry: FileEntry, application: URL? = nil) {
        guard check([entry]) else { return }
        let app: URL
        if let application { app = application }
        else {
            let panel = NSOpenPanel()
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.allowedContentTypes = [.application]
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.message = "选择打开「\(entry.name)」的应用"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            app = url
        }
        NSWorkspace.shared.open([entry.url], withApplicationAt: app, configuration: .init()) { [weak self] _, error in
            Task { @MainActor in
                if let error { showError("无法打开文件", error.localizedDescription) }
                else { self?.library.recordOpened(entry.url) }
            }
        }
    }

    func locate(_ url: URL) {
        let parent = url.deletingLastPathComponent()
        navigate(LocationReference(parent), selecting: [url.path])
    }

    func quickLook(_ entries: [FileEntry]) {
        guard let first = entries.first, check(entries) else { return }
        if preview?.visible == true { preview?.close(); return }
        let preview = FilePreview(entries: entries) { [weak self] in self?.focus(.files) }
        self.preview = preview
        if !preview.show() { info = first }
    }

    func showRemotePreview(_ entry: FileEntry, removing folder: URL) throws {
        preview?.close()
        let panel = FilePreview(entries: [entry]) { [weak self] in
            try? FileManager.default.removeItem(at: folder)
            self?.focus(.files)
        }
        preview = panel
        guard panel.show() else { throw FileProblem("快速查看不可用。") }
    }

    func copyPaths(_ urls: [URL]) {
        copyText(urls.map(\.path).joined(separator: "\n"))
    }

    func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func stash(_ entries: [FileEntry]) {
        guard check(entries) else { return }
        operations.addToStack(entries.map(\.url))
    }

    func check(_ entries: [FileEntry]) -> Bool {
        if let missing = entries.first(where: { (try? FileIdentity($0.url)) == nil }) {
            showError("项目已不可用", missing.url.path)
            refreshAll()
            return false
        }
        return true
    }

    func rename(_ entry: FileEntry, reference: FileReference, to name: String, pane: Pane) {
        guard name != entry.name, check([entry]) else { return }
        Task {
            do {
                if let undo = try await FileWorker.run({
                    try reference.verify(entry.url)
                    return try FileOperations.rename(entry.url, name: name)
                }) {
                    operations.recordUndo(undo, title: "撤销重命名")
                    pane.select(undo.current)
                    operations.notice = OperationNotice(title: "已重命名为 \(undo.current.lastPathComponent)", location: undo.current)
                    operations.revision += 1
                }
            } catch { showError("无法重命名「\(entry.name)」", error.localizedDescription) }
        }
    }

    func renameResult(_ entry: FileEntry, reference: FileReference, in pane: Pane) {
        let alert = NSAlert()
        alert.messageText = "重命名「\(entry.name)」"
        alert.informativeText = entry.url.deletingLastPathComponent().path
        let field = EntryNameField(frame: NSRect(x: 0, y: 0, width: 350, height: 24))
        field.stringValue = entry.name
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "重命名")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        DispatchQueue.main.async { field.selectName(includingExtension: entry.browsable) }
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        rename(entry, reference: reference, to: field.stringValue, pane: pane)
    }

    func confirmMove(_ sources: [FileReference], to destination: URL) -> Bool {
        let folders = Set(sources.map { $0.location.url.deletingLastPathComponent().path }).sorted()
        let alert = NSAlert()
        alert.messageText = "移动 \(sources.count) 项"
        alert.informativeText = "目标目录\n\(destination.path)\n\n来源目录"
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 390, height: 104))
        scroll.hasVerticalScroller = true
        let paths = NSTextView(frame: scroll.bounds)
        paths.string = folders.joined(separator: "\n")
        paths.isEditable = false
        paths.isSelectable = false
        paths.isVerticallyResizable = true
        paths.autoresizingMask = [.width]
        paths.textContainer?.widthTracksTextView = true
        paths.font = .systemFont(ofSize: NSFont.systemFontSize)
        paths.setAccessibilityLabel("来源目录")
        scroll.documentView = paths
        alert.accessoryView = scroll
        let move = alert.addButton(withTitle: "移动")
        move.keyEquivalent = "\r"
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = move
        return alert.runModal() == .alertFirstButtonReturn
    }

    func create(in directory: URL, folder: Bool) {
        let reference = FileReference(directory, follow: true)
        let suggested = folder ? "新建文件夹" : "新建文本文件.txt"
        let field = NSTextField(string: suggested)
        field.frame.size = CGSize(width: 320, height: 24)
        let alert = NSAlert()
        alert.messageText = folder ? "新建文件夹" : "新建空白文本文件"
        alert.informativeText = directory.path
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "创建")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue
        let target = pane
        Task {
            do {
                let url = try await FileWorker.run {
                    try reference.verify(directory)
                    return try FileOperations.create(in: directory, name: name, isDirectory: folder)
                }
                target.select(url)
                operations.revision += 1
            } catch { showError("无法创建项目", error.localizedDescription) }
        }
    }

    func trash(_ entries: [FileEntry]) {
        guard !entries.isEmpty, check(entries) else { return }
        let references = entries.map { FileReference($0.url) }
        Task {
            var records: [UndoRecord] = []
            var failures: [String] = []
            for reference in references {
                do {
                    records.append(try await FileWorker.run { try FileOperations.trash(reference.resolve()) })
                } catch { failures.append("\(reference.location.name) · \(error.localizedDescription)") }
            }
            if !records.isEmpty {
                operations.undoAction = UndoAction(title: "撤销移入废纸篓", records: records)
                operations.notice = OperationNotice(title: "已将 \(records.count) 项移入废纸篓")
                operations.revision += 1
            }
            if !failures.isEmpty { showError("部分项目无法移入废纸篓", failures.joined(separator: "\n")) }
        }
    }

    func transfer(_ urls: [URL], to target: URL, kind: TransferKind) {
        transfer(urls.map { FileReference($0) }, to: target, kind: kind)
    }

    func transfer(_ sources: [FileReference], to target: URL, kind: TransferKind) {
        guard !sources.isEmpty else { return }
        guard canWrite(target) else { showError("目标目录不可写", target.path); return }
        operations.enqueue(sources.map { TransferItem(reference: $0) }, target: target, kind: kind)
    }

    func transferStack(_ kind: TransferKind, itemID: UUID? = nil) {
        let sources = operations.stack.filter { itemID == nil || $0.id == itemID }
        guard !sources.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.message = itemID == nil ? "\(kind.title) \(sources.count) 个暂存项目到指定目录"
            : "\(kind.title)「\(sources[0].location.name)」到指定目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = other?.directory ?? pane.directory
        guard panel.runModal() == .OK, let target = panel.url else { return }
        guard canWrite(target) else { showError("目标目录不可写", target.path); return }
        operations.enqueue(sources.map { TransferItem(reference: $0.reference, stackID: $0.id) }, target: target, kind: kind)
    }

    func selectFolder(message: String, initial: URL? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.message = message
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = initial
        return panel.runModal() == .OK ? panel.url : nil
    }

    func grantLocation() {
        if let url = selectFolder(message: "选择要访问的目录", initial: pane.directory) { go(url) }
    }

    func canWrite(_ directory: URL) -> Bool {
        if RemoteMounts.shared.isReleasing(directory) || RemoteMounts.shared.isUnverifiedMountDestination(directory)
            || SMBMount.covering(directory)?.readOnly == true { return false }
        return FileManager.default.isWritableFile(atPath: directory.path)
        && (try? directory.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly != true
    }

    func toggleStack() {
        bottom = bottom == .stack ? nil : .stack
        if bottom == nil { focus(.files) }
    }

    func showTerminal(at specified: URL? = nil, new: Bool = false) {
        let embedded = workspaceModules.placement(of: .terminal) != .none
        if specified == nil, !new, isWorkspaceModuleVisible(.terminal), terminal != nil {
            hideWorkspaceModule(.terminal)
            return
        }
        if specified == nil, !new, bottom == .terminal {
            bottom = nil
            focus(.files)
            return
        }
        if specified == nil, let location = pane.remoteLocation {
            revealRemoteTerminal(at: location, new: new)
            return
        }
        if !new, specified == nil, terminal?.remote != nil,
           let previous = terminalSessions.last(where: { $0.remote == nil && !$0.exited }) {
            selectTerminal(previous)
            return
        }
        if new || specified != nil || terminal == nil || terminal?.remote != nil {
            guard let directory = specified ?? pane.directory else { return }
            let session = FileTerminal(directory: directory)
            terminalSessions.append(session)
            terminalID = session.id
        }
        if embedded { hiddenWorkspaceModules.remove(.terminal) }
        else { bottom = .terminal }
        focus(.terminal)
    }

    func selectTerminal(_ session: FileTerminal) {
        terminalID = session.id
        if workspaceModules.placement(of: .terminal) == .none { bottom = .terminal }
        else { hiddenWorkspaceModules.remove(.terminal) }
        focus(.terminal)
    }

    func closeTerminal() {
        guard let terminal, terminal.confirmClose() else { return }
        terminal.end()
        terminalSessions.removeAll { $0.id == terminal.id }
        if let next = terminalSessions.last { selectTerminal(next) }
        else {
            terminalID = nil
            bottom = nil
            focus(.files)
        }
    }

    func closeAllTerminals() {
        for session in terminalSessions { session.end() }
    }
}

@MainActor
@Observable
final class FileClipboard {
    static let shared = FileClipboard()
    private(set) var cutPaths: Set<String> = []
    private(set) var revision = 0
    private var changeCount = -1
    private var cutItems: [FileReference] = []
    private var cutShowsSource = false

    func write(_ urls: [URL], moving: Bool, showsSource: Bool = false) {
        guard !urls.isEmpty else { return }
        let board = NSPasteboard.general
        board.clearContents()
        board.writeObjects(urls.map { $0 as NSURL })
        changeCount = board.changeCount
        revision += 1
        cutPaths = moving ? Set(urls.map(\.path)) : []
        cutItems = moving ? urls.map { FileReference($0) } : []
        cutShowsSource = moving && showsSource
    }

    func refresh() {
        if changeCount != NSPasteboard.general.changeCount && !cutPaths.isEmpty {
            cutPaths.removeAll()
            cutItems.removeAll()
        }
    }

    var contents: [URL] {
        (NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    func marked(_ url: URL) -> Bool { changeCount == NSPasteboard.general.changeCount && cutPaths.contains(url.path) }

    func paste(using browser: Browser, to directory: URL) {
        let urls = contents
        let moving = urls.contains(where: marked)
        if moving {
            guard browser.canWrite(directory) else { showError("目标目录不可写", directory.path); return }
            let target = FileReference(directory, follow: true)
            let sources = cutItems
            let sourceChangeCount = changeCount
            if cutShowsSource, !browser.confirmMove(sources, to: directory) { return }
            guard sourceChangeCount == NSPasteboard.general.changeCount else {
                showError("剪贴板已变更", "请重新选择要移动的项目。")
                return
            }
            browser.operations.enqueue(sources.map { TransferItem(reference: $0) }, target: target, kind: .move)
            cutPaths.removeAll()
            cutItems.removeAll()
        } else {
            browser.transfer(urls, to: directory, kind: .copy)
        }
    }
}
