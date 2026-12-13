import AppKit
import Darwin
import FileCore
import Observation
import SwiftTerm
import SwiftUI

@MainActor
@Observable
final class FileTerminal: Identifiable {
    let id = UUID()
    let initialDirectory: URL
    let remote: RemoteTerminalSession?
    private(set) var remoteDirectory: RemotePath?
    private(set) var directory: URL
    private(set) var exited = false
    private var processName: String?
    private var started = false
    @ObservationIgnored let view = DroppableTerminalView(frame: .zero)
    @ObservationIgnored private var monitor: Task<Void, Never>?

    convenience init(remote: RemoteTerminalSession) {
        self.init(directory: FileManager.default.homeDirectoryForCurrentUser, remote: remote)
    }

    init(directory: URL, remote: RemoteTerminalSession? = nil) {
        self.directory = directory
        self.remote = remote
        initialDirectory = directory
        view.setAccessibilityLabel(remote == nil ? "本机终端" : "远程 SSH 终端")
        view.nativeForegroundColor = .labelColor
        view.nativeBackgroundColor = .textBackgroundColor
        view.caretColor = .controlAccentColor
        view.registerForDraggedTypes([.fileURL, .init(RemoteDrag.type.identifier)])
        view.onFiles = { [weak self] in self?.insert($0) == true }
        view.onRemoteFiles = { [weak self] in self?.insertRemote($0) == true }
    }

    var displayDirectory: String {
        if let remote { return remote.endpoint.label + " · " + (remoteDirectory?.absolute ?? "等待远程 Shell 报告目录") }
        return directory.path
    }

    func start() {
        guard !started else { return }
        started = true
        view.startProcess(executable: remote == nil ? "/bin/zsh" : "/usr/bin/ssh", args: remote?.arguments ?? ["-l", "-i"],
                          environment: environment(), currentDirectory: initialDirectory.path)
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self else { return }
                self.poll()
                if self.exited { return }
            }
        }
    }

    private func environment() -> [String] {
        var environment = remote?.environment ?? ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "Macosplorer"
        environment["SHELL"] = "/bin/zsh"
        environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
        return environment.map { "\($0.key)=\($0.value)" }
    }

    private func poll() {
        guard let process = view.process, process.running, process.shellPid > 0 else {
            exited = started
            return
        }
        if let remote {
            if let current = view.getTerminal().hostCurrentDirectory,
               let url = URLComponents(string: current), url.scheme == "file",
               let path = try? RemotePath(url.path) { remoteDirectory = path }
            processName = remote.endpoint.label
            return
        }
        var info = proc_vnodepathinfo()
        let length = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        if proc_pidinfo(process.shellPid, PROC_PIDVNODEPATHINFO, 0, &info, length) == length {
            let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { buffer -> String? in
                guard let address = buffer.bindMemory(to: CChar.self).baseAddress else { return nil }
                return String(validatingUTF8: address)
            }
            if let path, path.hasPrefix("/"), path != directory.path { directory = URL(fileURLWithPath: path) }
        }
        let foreground = tcgetpgrp(process.childfd)
        if foreground > 0, foreground != process.shellPid {
            var command = [CChar](repeating: 0, count: Int(MAXCOMLEN) * 4)
            let count = command.withUnsafeMutableBufferPointer {
                proc_name(foreground, $0.baseAddress, UInt32($0.count))
            }
            processName = count > 0 ? String(cString: command) : "PID \(foreground)"
        } else {
            processName = nil
        }
    }

    func insertionIssue(for urls: [URL]) -> String? {
        if exited { return "终端会话已结束。" }
        if urls.isEmpty { return "请选择本机文件。" }
        if remote != nil { return "SSH 终端无法访问本机路径。" }
        return nil
    }

    func insertionIssue(for drop: RemoteDrag) -> String? {
        do {
            _ = try remoteArguments(for: drop)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @discardableResult
    func insert(_ urls: [URL]) -> Bool {
        guard insertionIssue(for: urls) == nil else { return false }
        insertArguments(urls.map(\.path))
        return true
    }

    @discardableResult
    func insertRemote(_ drop: RemoteDrag) -> Bool {
        guard let arguments = try? remoteArguments(for: drop) else { return false }
        insertArguments(arguments)
        return true
    }

    private func remoteArguments(for drop: RemoteDrag) throws -> [String] {
        if exited { throw FileProblem("终端会话已结束。") }
        if drop.paths.isEmpty { throw FileProblem("请选择远程文件。") }
        guard let mapping = Library.shared.remoteMappings.first(where: { $0.id == drop.location.mappingID && $0.enabled }),
              let endpoint = RemoteSessions.shared.endpoint(for: mapping) else { throw FileProblem("远程位置未连接。") }
        guard drop.peer.map({ $0 == endpoint.peer }) != false, drop.mappingRoot.map({ $0 == mapping.remoteRoot }) != false else {
            throw FileProblem("远程来源端点或映射已变更。")
        }
        if let remote {
            guard remote.transport.configuration.id == mapping.connectionID, remote.endpoint.peer == endpoint.peer else {
                throw FileProblem("所选文件与当前 SSH 终端使用不同的连接。")
            }
            return drop.paths.map(\.absolute)
        }
        return try drop.paths.map { path in
            guard let address = RemoteAddress.url(scheme: "scp", endpoint: endpoint, path: path) else {
                throw FileProblem("无法生成所选文件的 SCP 地址。")
            }
            return address
        }
    }

    private func insertArguments(_ arguments: [String]) {
        guard !exited, !arguments.isEmpty else { return }
        let text = arguments.map(ShellArgument.quote).joined(separator: " ")
        if view.getTerminal().bracketedPasteMode {
            view.send(txt: "\u{1b}[200~" + text + "\u{1b}[201~")
        } else {
            view.send(txt: text)
        }
        requestFocus()
    }

    func requestFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let view = self?.view else { return }
            view.window?.makeFirstResponder(view)
        }
    }

    func confirmClose() -> Bool {
        guard started && !exited else { return true }
        poll()
        guard let processName else { return true }
        let alert = NSAlert()
        alert.messageText = "终端中仍有任务运行"
        alert.informativeText = "关闭会话将结束「\(processName)」。"
        alert.addButton(withTitle: "保留会话")
        alert.addButton(withTitle: "结束任务并关闭").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func end() {
        monitor?.cancel()
        view.terminate()
    }
}

final class DroppableTerminalView: LocalProcessTerminalView {
    var onFiles: (([URL]) -> Bool)?
    var onRemoteFiles: ((RemoteDrag) -> Bool)?
    private var theme = AppTheme.standard

    func applyTheme(_ next: AppTheme) {
        guard theme != next else { return }
        theme = next
        let palette = next.palette
        nativeForegroundColor = palette?.text ?? .labelColor
        nativeBackgroundColor = palette?.surface ?? .textBackgroundColor
        caretColor = palette?.accent ?? .controlAccentColor
    }

    private func urls(_ sender: NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if sender.draggingPasteboard.types?.contains(.init(RemoteDrag.type.identifier)) == true { return .copy }
        return urls(sender).isEmpty ? super.draggingEntered(sender) : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if let data = sender.draggingPasteboard.data(forType: .init(RemoteDrag.type.identifier)),
           let payload = try? JSONDecoder().decode(RemoteDrag.self, from: data) {
            return onRemoteFiles?(payload) == true
        }
        let paths = urls(sender)
        guard !paths.isEmpty else { return super.performDragOperation(sender) }
        return onFiles?(paths) == true
    }
}

struct TerminalSurface: NSViewRepresentable {
    @Environment(\.appTheme) private var theme
    let terminal: FileTerminal
    let focusOnMount: Bool

    func makeNSView(context: Context) -> DroppableTerminalView {
        terminal.view.applyTheme(theme)
        terminal.start()
        if focusOnMount { terminal.requestFocus() }
        return terminal.view
    }

    func updateNSView(_ nsView: DroppableTerminalView, context: Context) {
        nsView.applyTheme(theme)
    }
}
