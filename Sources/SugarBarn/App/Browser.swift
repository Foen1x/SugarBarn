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
    private(set) var isSleeping = false
    @ObservationIgnored var inactiveSince: ContinuousClock.Instant?

    convenience init(_ location: LocationReference?, hidden: Bool) {
        self.init(initial: Pane.HistoryLocation(location: location), hidden: hidden)
    }

    init(initial: Pane.HistoryLocation, hidden: Bool, observing: Bool = true) {
        left = Pane(initial: initial, showHidden: hidden, observing: observing)
    }

    var active: Pane { onRight && split ? right ?? left : left }
    var opposite: Pane? { split ? (onRight ? left : right) : nil }
    var label: String { left.title }

    func setVisible(_ visible: Bool, now: ContinuousClock.Instant) {
        if visible {
            inactiveSince = nil
            isSleeping = false
        } else if inactiveSince == nil {
            inactiveSince = now
        }
        left.setObserving(visible)
        right?.setObserving(visible && split)
    }

    func sleep() {
        guard !isSleeping else { return }
        left.evictListing()
        right?.evictListing()
        isSleeping = true
    }
}

enum BottomPanel { case stack, terminal }
enum TextFocus: Hashable { case address, search }
enum FocusTarget { case files, address, search, sidebar, terminal }

@MainActor
@Observable
final class Browser {
    let library = Library.shared
    let operations: OperationCenter
    var tabs: [BrowserTab] = []
    var activeID = UUID()
    var workspaceID: UUID?
    var workspaceModules = WorkspaceModuleLayout.productDefault
    var hiddenWorkspaceModules: Set<WorkspaceModule> = []
    var editingWorkspaceModules = false
    var showingWorkspaces = false
    var resourceLibraryDraft: ResourceLibraryEdit?
    var bottom: BottomPanel?
    private(set) var showsStackWhileDragging = false
    @ObservationIgnored private var stackDragSources: [FileReference] = []
    @ObservationIgnored weak var stackDropView: NSView?
    @ObservationIgnored var recentFolderDropViews: [String: RecentFolderDropArea] = [:]
    var showingTasks = false
    var showingClipboardHistory = false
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
    var openApplicationRequest: OpenApplicationRequest?
    var showingInspector = false
    var permissionRequest: PermissionRequest?
    var comparisonRequest: ComparisonRequest?
    var syncRequest: ComparisonRequest?
    var diskSurveyRequest: DiskSurveyRequest?
    var developerToolRequest: DeveloperToolRequest?
    @ObservationIgnored weak var toolbarMeasure: NSView?
    @ObservationIgnored var addressGeneration = 0
    var remotePairingRequest: RemotePairingRequest?
    var legacySCPRequest: RemoteMapping?
    var remoteActionPreview: RemoteAction?
    var showingRemoteActions = false
    var remoteActionQueued = false
    var archiveRequest: ArchiveRequest?
    var batchRename: BatchRenameRequest?
    var advancedSearchRequest: AdvancedSearchRequest?
    var dragMessage: String?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private var windowFrameBeforeMaximizing: NSRect?
    @ObservationIgnored private var maximizedWindowFrame: NSRect?
    @ObservationIgnored private var preview: FilePreview?
    @ObservationIgnored private var tabExpiry: Task<Void, Never>?
    @ObservationIgnored private var directoryChanges: DirectoryChanges.Subscription?

    init(operations: OperationCenter? = nil) {
        self.operations = operations ?? .shared
        if library.settings.startup == .workspace, let snapshot = library.workspace {
            restoreWorkspace(currentNamedLayout(in: snapshot))
        }
        if tabs.isEmpty {
            let initial = library.settings.startupFolder ?? defaultLocation
            let tab = BrowserTab(initial, hidden: library.settings.hidden)
            tabs = [tab]
            activeID = tab.id
        } else if !tabs.contains(where: { $0.id == activeID }) {
            activeID = tabs[0].id
        }
        directoryChanges = DirectoryChanges.shared.subscribe { [weak self] change in
            guard let self else { return false }
            if !change.renames.isEmpty { self.followRenamedFolders(change.renamedFolders) }
            return true
        }
    }

    var defaultLocation: LocationReference { LocationReference(FileManager.default.homeDirectoryForCurrentUser) }
    var tab: BrowserTab { tabs.first { $0.id == activeID } ?? tabs[0] }
    var pane: Pane { tab.active }
    var other: Pane? { tab.opposite }
    var settings: Preferences { library.settings }
    var selectedFileIconTheme: FileIconTheme { FileIconThemeStore.shared.selection(settings.selectedFileIconTheme) }

    func saveWorkspace() {
        library.workspace = currentNamedLayout(in: workspaceSnapshot())
    }

    func openTab(_ location: LocationReference?, activate: Bool = true) {
        openTab(at: Pane.HistoryLocation(location: location), activate: activate)
    }

    func openTab(at location: Pane.HistoryLocation, activate: Bool = true) {
        let tab = BrowserTab(initial: location, hidden: settings.hidden, observing: false)
        tabs.append(tab)
        if activate { activateTab(tab) }
        else { updateTabActivity(); saveWorkspace() }
    }

    func newTab() {
        let initial = settings.newTabLocation == .folder
            ? Pane.HistoryLocation(location: settings.newTabFolder ?? defaultLocation)
            : tab.left.currentHistoryLocation
        let next = BrowserTab(initial: initial, hidden: settings.hidden, observing: false)
        let index = tabs.firstIndex { $0.id == activeID }.map { $0 + 1 } ?? tabs.count
        tabs.insert(next, at: index)
        activateTab(next)
    }

    func activateTab(_ target: BrowserTab) {
        activeID = target.id
        updateTabActivity()
        recordViewedFolder()
        focus(.files)
        saveWorkspace()
    }

    func updateTabActivity() {
        for tab in tabs { tab.setVisible(tab.id == activeID, now: .now) }
        scheduleTabExpiry()
    }

    func scheduleTabExpiry(now: ContinuousClock.Instant = .now) {
        tabExpiry?.cancel()
        tabExpiry = nil
        guard let lifetime = (settings.tabCacheLifetime ?? .fiveMinutes).duration else { return }
        var nextDeadline: ContinuousClock.Instant?
        for tab in tabs where !tab.isSleeping {
            guard let inactiveSince = tab.inactiveSince else { continue }
            let deadline = inactiveSince + lifetime
            if deadline <= now { tab.sleep() }
            else if nextDeadline.map({ deadline < $0 }) ?? true { nextDeadline = deadline }
        }
        if let nextDeadline {
            tabExpiry = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: nextDeadline, tolerance: .seconds(1)) }
                catch { return }
                self?.scheduleTabExpiry()
            }
        }
    }

    func cycleTab(_ delta: Int) {
        let index = tabs.firstIndex { $0.id == activeID } ?? 0
        activateTab(tabs[(index + delta + tabs.count) % tabs.count])
    }

    func closeTab(_ target: BrowserTab) {
        guard let index = tabs.firstIndex(where: { $0.id == target.id }) else { return }
        // Removed panes can still be retained by a pending AppKit update.
        target.setVisible(false, now: .now)
        if tabs.count == 1 {
            let replacement = BrowserTab(defaultLocation, hidden: settings.hidden)
            tabs = [replacement]
            activateTab(replacement)
            return
        }
        tabs.remove(at: index)
        if activeID == target.id { activateTab(tabs[min(index, tabs.count - 1)]) }
        else { scheduleTabExpiry(); saveWorkspace() }
    }

    func toggleSplit() {
        if tab.split {
            if tab.onRight, let right = tab.right {
                tab.left.navigate(right.currentHistoryLocation)
            }
            tab.right?.setObserving(false)
            tab.split = false
            tab.onRight = false
            tab.right = nil
        } else {
            tab.right = Pane(initial: tab.left.currentHistoryLocation, showHidden: settings.hidden)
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

    func navigate(_ location: LocationReference?, in pane: Pane? = nil, selecting: Set<String> = [],
                  focusFiles: Bool = true, startsBrowseRoot: Bool = false) {
        let target = pane ?? self.pane
        target.navigate(location, selecting: selecting, startsBrowseRoot: startsBrowseRoot)
        recordViewedFolder(target)
        if focusFiles { focus(.files) }
        saveWorkspace()
    }

    func go(_ url: URL, focusFiles: Bool = true, startsBrowseRoot: Bool = false) {
        navigate(LocationReference(url), focusFiles: focusFiles, startsBrowseRoot: startsBrowseRoot)
    }

    func showRecentFiles() {
        pane.navigateToRecentFiles()
        focus(.files)
        saveWorkspace()
    }

    @discardableResult
    func stepHistory(backward: Bool) -> Bool {
        let entries = backward ? pane.historyBack : pane.historyForward
        guard let index = entries.first?.0 else { return false }
        goHistory(index)
        return true
    }

    func toggleWindowMaximized() {
        guard let window, !window.styleMask.contains(.fullScreen),
              let screen = window.screen ?? NSScreen.main else { return }
        if let previous = windowFrameBeforeMaximizing, let maximized = maximizedWindowFrame,
           window.frame.integral == maximized.integral {
            windowFrameBeforeMaximizing = nil
            maximizedWindowFrame = nil
            if NSScreen.screens.contains(where: { $0.visibleFrame.contains(previous) }) {
                window.setFrame(previous, display: true)
            } else {
                let visible = screen.visibleFrame
                let size = NSSize(width: min(previous.width, visible.width), height: min(previous.height, visible.height))
                window.setFrame(NSRect(x: min(max(previous.minX, visible.minX), visible.maxX - size.width),
                                       y: min(max(previous.minY, visible.minY), visible.maxY - size.height),
                                       width: size.width, height: size.height), display: true)
            }
        } else {
            windowFrameBeforeMaximizing = window.frame
            window.setFrame(screen.visibleFrame, display: true)
            maximizedWindowFrame = window.frame
        }
    }

    func goHistory(_ index: Int, pane: Pane? = nil) {
        let target = pane ?? self.pane
        target.jump(index)
        recordViewedFolder(target)
        focus(.files)
        saveWorkspace()
    }

    func goUp() {
        pane.up()
        recordViewedFolder()
        focus(.files)
        saveWorkspace()
    }

    var canGoUp: Bool {
        if let remote = pane.remoteLocation { return remote.path.parent() != nil }
        return pane.directory.map { $0.path != "/" } == true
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

    func openAddress(_ input: String) async throws {
        addressGeneration += 1
        try Task.checkCancellation()
        if !input.isEmpty, input.utf8.elementsEqual(editableAddress.utf8) { return }
        let address = input.hasPrefix("/") || input.hasPrefix("~/") || input.contains(":/")
            ? input : input.trimmingCharacters(in: .whitespacesAndNewlines)
        if try await handleRemoteAddress(address) { return }
        let expanded = (address as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { throw FileProblem("请输入绝对路径或以 ~/ 开头的路径。") }
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        if let current = pane.directory, current.standardizedFileURL.path == url.path { return }
        let entry = try FileEntry(url)
        _ = try FileIdentity(url)
        if entry.browsable { go(url) } else { open([entry]) }
    }

    var editableAddress: String {
        pane.remoteLocation?.path.absolute ?? pane.directory?.path ?? pane.location?.url.path ?? ""
    }

    var addressLeaf: String {
        if let remote = pane.remoteLocation { return remote.path.components.last ?? "/" }
        guard let url = pane.directory ?? pane.location?.url else { return "" }
        return url.path == "/" ? "/" : url.lastPathComponent
    }

    func copyAddress() {
        guard !editableAddress.isEmpty else { return }
        guard let remote = pane.remoteLocation, let mapping = pane.remoteMapping else {
            copyText(editableAddress)
            return
        }
        if let endpoint = RemoteSessions.shared.endpoint(for: mapping),
           let address = RemoteAddress.url(scheme: "sftp", endpoint: endpoint, path: remote.path) {
            copyText(address)
            return
        }
        guard let connection = library.sshConnections.first(where: { $0.id == mapping.connectionID }) else {
            copyText(remote.path.absolute)
            return
        }
        if connection.source == .openSSH {
            copyText(connection.alias + ":" + remote.path.absolute)
        } else if let address = RemoteAddress.url(scheme: "sftp", host: connection.host, port: connection.port,
                                                 account: connection.account, path: remote.path) {
            copyText(address)
        } else { copyText(remote.path.absolute) }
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

    func openLocation(_ reference: LocationReference, startsBrowseRoot: Bool = false) {
        if reference.volume?.smbURL != nil {
            // The directory listing checks connectivity off the main thread.
            navigate(reference, startsBrowseRoot: startsBrowseRoot)
            return
        }
        guard let url = reference.availableURL else {
            library.refreshVolumes()
            showError("位置离线", "请重新连接「\(reference.volume?.name ?? reference.name)」。\n\(reference.url.path)")
            return
        }
        if let entry = try? FileEntry(url), (try? FileIdentity(url)) != nil {
            if startsBrowseRoot && entry.browsable { navigate(reference, startsBrowseRoot: true) }
            else { open([entry]) }
        } else { showError("无法打开位置", url.path) }
    }

    func openWith(_ entry: FileEntry, setsDefault: Bool = false) {
        guard check([entry]) else { return }
        openApplicationRequest = OpenApplicationRequest(entry: entry, setsDefault: setsDefault)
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

    func copyNames(_ entries: [FileEntry]) {
        copyText(entries.map(\.name).joined(separator: "\n"))
    }

    func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        FileClipboard.shared.refresh()
    }

    func stash(_ entries: [FileEntry]) {
        guard check(entries) else { return }
        operations.addToStack(entries.map(\.url))
    }

    func check(_ entries: [FileEntry]) -> Bool {
        if let missing = entries.first(where: { (try? FileIdentity($0.url)) == nil }) {
            showError("项目已不可用", missing.url.path)
            DirectoryChanges.shared.submit(DirectoryChange(paths: [missing.url], immediate: true))
            return false
        }
        return true
    }

    func rename(_ entry: FileEntry, reference: FileReference, to name: String, pane: Pane) {
        guard name != entry.name, check([entry]) else { return }
        let origin = pane.currentHistoryLocation
        let originalSelection = pane.selection
        Task {
            do {
                if let undo = try await FileWorker.run({
                    try reference.verify(entry.url)
                    return try FileOperations.rename(entry.url, name: name)
                }) {
                    operations.recordUndo(undo, title: "撤销重命名")
                    if undo.identity.directory { library.followMovedQuickAccessFolders([(entry.url, undo.current)]) }
                    if originalSelection.contains(entry.id), pane.selection == originalSelection, pane.currentHistoryLocation == origin {
                        pane.select(undo.current)
                    }
                    operations.notice = OperationNotice(title: "已重命名为 \(undo.current.lastPathComponent)", location: undo.current)
                    var change = DirectoryChange(immediate: true)
                    change.recordRename(from: entry.url, to: undo.current, identity: undo.identity)
                    DirectoryChanges.shared.submit(change)
                }
            } catch { showError("无法重命名「\(entry.name)」", error.localizedDescription) }
        }
    }

    private func followRenamedFolders(_ renames: [URL: URL]) {
        guard !renames.isEmpty else { return }
        let moves = renames.sorted { $0.key.pathComponents.count > $1.key.pathComponents.count }
        let previous = pane.currentHistoryLocation
        var changed = false
        for tab in tabs {
            if tab.left.followRenamedFolders(moves) { changed = true }
            if tab.right?.followRenamedFolders(moves) == true { changed = true }
        }
        if pane.currentHistoryLocation != previous { recordViewedFolder() }
        if changed { saveWorkspace() }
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
                if target.directory?.path == directory.path { target.select(url) }
                DirectoryChanges.shared.submit(DirectoryChange(paths: [url], immediate: true))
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
                DirectoryChanges.shared.submit(DirectoryChange(paths: records.map(\.original), immediate: true))
            }
            if !failures.isEmpty { showError("部分项目无法移入废纸篓", failures.joined(separator: "\n")) }
        }
    }

    func transfer(_ urls: [URL], to target: URL, kind: TransferKind) {
        guard !urls.isEmpty, let targetReference = writableTransferTarget(target) else { return }
        let items = urls.map { TransferItem(reference: FileReference($0)) }
        operations.enqueue(items, target: targetReference, kind: kind)
    }

    func transfer(_ sources: [FileReference], to target: URL, kind: TransferKind) {
        guard !sources.isEmpty, let targetReference = writableTransferTarget(target) else { return }
        operations.enqueue(sources.map { TransferItem(reference: $0) }, target: targetReference, kind: kind)
    }

    private func writableTransferTarget(_ target: URL) -> FileReference? {
        guard canWrite(target) else { showError("目标目录不可写", target.path); return nil }
        return FileReference(target, follow: true)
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

    func beginStackDrag(_ references: [FileReference]) {
        guard !references.isEmpty else { return }
        stackDragSources = references
        showsStackWhileDragging = true
    }

    func cancelStackDrag() {
        stackDragSources = []
        showsStackWhileDragging = false
        recentFolderDropViews.removeAll()
    }

    func recordViewedFolder(_ target: Pane? = nil) {
        let target = target ?? pane
        guard target.remoteLocation == nil, target.resourceLibraryID == nil,
              let path = target.directory, let location = target.location,
              path.standardizedFileURL.path == location.availableURL?.standardizedFileURL.path else { return }
        library.recordFolderVisit(location)
    }

    var showsRecentFolderDrop: Bool {
        showsStackWhileDragging && settings.recentFolderDropEnabled && settings.recentAccessEnabled
    }

    func recentFolder(at point: NSPoint, in window: NSWindow?) -> LocationReference? {
        guard showsRecentFolderDrop, let window else { return nil }
        return library.recentFolders.first { folder in
            guard let view = recentFolderDropViews[folder.id]?.view, view.window === window else { return false }
            return view.bounds.intersection(view.visibleRect).contains(view.convert(point, from: nil))
        }
    }

    @discardableResult
    func acceptRecentFolderDrop(_ folder: LocationReference) -> Bool {
        guard showsRecentFolderDrop, !stackDragSources.isEmpty,
              let directory = folder.availableURL, canWrite(directory) else { return false }
        let sources = stackDragSources
        guard let urls = try? sources.map({ try $0.resolve() }),
              urls.allSatisfy({ (try? FileOperations.destinationAllowed(source: $0, directory: directory)) != nil }) else { return false }
        let flags = NSEvent.modifierFlags
        let kind = flags.contains(.option) ? .copy : FileOperations.defaultKind(sources: urls, target: directory)
        guard kind == .copy || urls.contains(where: {
            $0.deletingLastPathComponent().resolvingSymlinksInPath() != directory.resolvingSymlinksInPath()
        }) else { return false }
        cancelStackDrag()
        transfer(sources, to: directory, kind: kind)
        return true
    }

    @discardableResult
    func acceptStackDrag() -> Bool {
        let references = stackDragSources
        cancelStackDrag()
        guard !references.isEmpty else { return false }
        operations.addToStack(references: references)
        bottom = .stack
        return true
    }

    func stackContains(_ point: NSPoint, in window: NSWindow?) -> Bool {
        guard let view = stackDropView, let window, view.window === window else { return false }
        let screenPoint = window.convertPoint(toScreen: point)
        let panelBounds = view.bounds.intersection(view.visibleRect)
        let screenBounds = window.convertToScreen(view.convert(panelBounds, to: nil))
        return screenBounds.contains(screenPoint)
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
    private(set) var hasFiles = false
    @ObservationIgnored private var changeCount = -1
    @ObservationIgnored private var monitor: Timer?
    private var cutItems: [FileReference] = []
    private var cutShowsSource = false

    func write(_ urls: [URL], moving: Bool, showsSource: Bool = false) {
        guard !urls.isEmpty else { return }
        refresh()
        let board = NSPasteboard.general
        board.clearContents()
        board.writeObjects(urls.map { $0 as NSURL })
        changeCount = board.changeCount
        hasFiles = board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        revision += 1
        cutPaths = moving ? Set(urls.map(\.path)) : []
        cutItems = moving ? urls.map { FileReference($0) } : []
        cutShowsSource = moving && showsSource
        if !moving { capture(board) }
    }

    func refresh(recordHistory: Bool = true) {
        let board = NSPasteboard.general
        let count = board.changeCount
        guard count != changeCount else { return }
        changeCount = count
        hasFiles = board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        cutPaths.removeAll()
        cutItems.removeAll()
        if recordHistory { capture(board) }
    }

    func monitorForeground(_ active: Bool) {
        monitor?.invalidate()
        monitor = nil
        let recording = Library.shared.settings.clipboardHistoryEnabled
        refresh(recordHistory: changeCount != -1)
        guard active || recording else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        monitor = timer
    }

    private func capture(_ board: NSPasteboard) {
        let count = board.changeCount
        guard Library.shared.settings.clipboardHistoryEnabled,
              let snapshot = ClipboardSnapshot(pasteboard: board), board.changeCount == count else { return }
        ClipboardHistory.shared.record(snapshot)
    }

    func restore(_ snapshot: ClipboardSnapshot) -> Bool {
        refresh()
        let copied = snapshot.copy(to: .general)
        refresh(recordHistory: false)
        return copied
    }

    var contents: [URL] {
        (NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    func paste(using browser: Browser, to directory: URL) {
        DirectoryMetrics.event("Paste Requested")
        refresh()
        let urls = contents
        let moving = urls.contains { cutPaths.contains($0.path) }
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
