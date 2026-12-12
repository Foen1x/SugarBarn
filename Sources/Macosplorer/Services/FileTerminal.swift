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
    private(set) var directory: URL
    private(set) var exited = false
    private var processName: String?
    private var started = false
    @ObservationIgnored let view = DroppableTerminalView(frame: .zero)
    @ObservationIgnored private var monitor: Task<Void, Never>?

    init(directory: URL) {
        self.directory = directory
        initialDirectory = directory
        view.setAccessibilityLabel("本机终端")
        view.nativeForegroundColor = .labelColor
        view.nativeBackgroundColor = .textBackgroundColor
        view.caretColor = .controlAccentColor
        view.registerForDraggedTypes([.fileURL])
        view.onFiles = { [weak self] in self?.insert($0) }
    }

    func start() {
        guard !started else { return }
        started = true
        view.startProcess(executable: "/bin/zsh", args: ["-l", "-i"],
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
        var environment = ProcessInfo.processInfo.environment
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

    func insert(_ urls: [URL]) {
        guard !exited, !urls.isEmpty else { return }
        let text = urls.map { ShellArgument.quote($0.path) }.joined(separator: " ")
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
    var onFiles: (([URL]) -> Void)?

    private func urls(_ sender: NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        urls(sender).isEmpty ? super.draggingEntered(sender) : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let paths = urls(sender)
        guard !paths.isEmpty else { return super.performDragOperation(sender) }
        onFiles?(paths)
        return true
    }
}

struct TerminalSurface: NSViewRepresentable {
    let terminal: FileTerminal

    func makeNSView(context: Context) -> DroppableTerminalView {
        terminal.start()
        terminal.requestFocus()
        return terminal.view
    }

    func updateNSView(_ nsView: DroppableTerminalView, context: Context) {}
}
