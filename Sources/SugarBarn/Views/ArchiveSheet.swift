import AppKit
import FileCore
import SwiftUI

struct ArchivePreset: Codable, Identifiable {
    var id = UUID()
    let name: String
    let format: ArchiveFormat
    let target: LocationReference
    let includeHidden: Bool
}

struct ArchiveRequest: Identifiable {
    let id = UUID()
    let sources: [FileReference]
    let target: FileReference
    let extracting: Bool
}

extension Browser {
    func archiveCommand(_ entries: [FileEntry], in pane: Pane, extracting: Bool = false) -> FileCommand {
        let archiveTypes = ["zip", "tar", "tgz", "gz", "xz", "bz2", "7z"]
        let reason: String?
        if extracting {
            reason = entries.count == 1 && entries.first.map {
                !$0.isDirectory && archiveTypes.contains($0.url.pathExtension.lowercased())
            } == true ? nil : "请选择一个 ZIP、TAR 或 7z 归档"
        } else {
            reason = entries.isEmpty ? "请先选择项目" : nil
        }
        return FileCommand(title: menuCommandName(extracting ? "extract" : "compress"),
                           icon: extracting ? "folder.badge.plus" : "archivebox", key: extracting ? "extract" : "compress", reason: reason) {
            guard let first = entries.first else { return }
            let target = pane.directory ?? first.url.deletingLastPathComponent()
            self.archiveRequest = ArchiveRequest(sources: entries.map { FileReference($0.url) },
                                                 target: FileReference(target, follow: true), extracting: extracting)
        }
    }

    func shareCommand(_ entries: [FileEntry]) -> FileCommand {
        FileCommand(title: "共享…", icon: "square.and.arrow.up", key: "share", reason: entries.isEmpty ? "请先选择项目" : nil) {
            guard self.check(entries), let view = NSApp.keyWindow?.contentView else { return }
            let picker = NSSharingServicePicker(items: entries.map(\.url))
            let pointer = view.convert(view.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
            let position = view.bounds.contains(pointer) ? pointer : CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            picker.show(relativeTo: CGRect(origin: position, size: CGSize(width: 1, height: 1)), of: view, preferredEdge: .minY)
        }
    }

    func systemTerminalCommand(_ directory: URL?) -> FileCommand {
        FileCommand(title: "在系统终端中打开", icon: "terminal", key: "systemTerminal",
                    reason: directory == nil ? "当前无可用目录" : nil) {
            guard let directory,
                  let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
                showError("无法打开系统终端", "未找到 Terminal。")
                return
            }
            let location = FileReference(directory, follow: true)
            do {
                let url = try location.resolve()
                NSWorkspace.shared.open([url], withApplicationAt: terminal, configuration: .init()) { _, error in
                    if let error {
                        Task { @MainActor in showError("无法打开系统终端", error.localizedDescription) }
                    }
                }
            } catch { showError("无法打开系统终端", error.localizedDescription) }
        }
    }
}

struct ArchiveSheet: View {
    let browser: Browser
    let request: ArchiveRequest
    @Environment(\.dismiss) private var dismiss
    @State private var format = ArchiveFormat.zip
    @State private var includeHidden = false
    @State private var password = ""
    @State private var archiveName: String
    @State private var target: FileReference
    @State private var presetID: UUID?
    @State private var presetName = ""

    init(browser: Browser, request: ArchiveRequest) {
        self.browser = browser
        self.request = request
        _target = State(initialValue: request.target)
        let sourceName = request.sources.first?.location.url.deletingPathExtension().lastPathComponent ?? ""
        _archiveName = State(initialValue: request.sources.count == 1 ? sourceName : "归档")
    }

    private var outputName: String? {
        let stem = archiveName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (try? FileOperations.validatedName(stem)) != nil else { return nil }
        let suffix = "." + format.fileExtension
        return stem.lowercased().hasSuffix(suffix) ? stem : stem + suffix
    }

    private var canStart: Bool {
        guard let url = try? target.resolve(), browser.canWrite(url) else { return false }
        return request.extracting || (outputName != nil && (format != .encryptedZIP || !password.isEmpty))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.extracting ? "解压归档" : "创建归档").font(.title2)
            Text(request.extracting ? request.sources.first?.location.name ?? "" : "已选 \(request.sources.count) 项")
                .foregroundStyle(.secondary)
            if !request.extracting { creationFields }
            HStack {
                Text("目标目录")
                Text(target.location.url.path).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(target.location.url.path)
                Spacer()
                Button("选择…") { chooseFolder() }
            }
            if request.extracting || format == .encryptedZIP {
                SecureField(request.extracting ? "归档密码（如有）" : "归档密码", text: $password)
            }
            if let url = target.location.availableURL, !browser.canWrite(url) {
                Text("目标目录只读或无写入权限。").font(.caption).foregroundStyle(.red)
            } else if target.location.availableURL == nil {
                Text("目标目录已离线。").font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.extracting ? "解压" : "创建", action: submit)
                    .keyboardShortcut(.defaultAction).disabled(!canStart)
            }
        }
        .padding(20).frame(width: 550)
    }

    private var creationFields: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("归档预设", selection: $presetID) {
                Text("自定义").tag(nil as UUID?)
                ForEach(browser.library.archivePresets) { preset in Text(preset.name).tag(Optional(preset.id)) }
            }
            .onChange(of: presetID) { _, id in
                if let preset = browser.library.archivePresets.first(where: { $0.id == id }) {
                    format = preset.format
                    includeHidden = preset.includeHidden
                    target = FileReference(location: preset.target, follow: true)
                    presetName = preset.name
                }
            }
            Picker("格式", selection: $format) {
                ForEach(ArchiveFormat.allCases) { Text($0.rawValue).tag($0) }
            }
            HStack {
                TextField("归档名称", text: $archiveName)
                Text(".\(format.fileExtension)").foregroundStyle(.secondary)
                Toggle("纳入隐藏项", isOn: $includeHidden)
            }
            HStack {
                TextField("预设名称", text: $presetName)
                Button("保存预设", action: savePreset)
                    .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (try? target.resolve()) == nil)
                if let presetID {
                    Button("移除预设") {
                        browser.library.archivePresets.removeAll { $0.id == presetID }
                        self.presetID = nil
                        presetName = ""
                    }
                }
            }
        }
    }

    private func chooseFolder() {
        guard let url = browser.selectFolder(message: "选择归档目标目录", initial: target.location.availableURL) else { return }
        target = FileReference(url, follow: true)
    }

    private func savePreset() {
        let name = presetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = try? target.resolve(), !name.isEmpty else { return }
        let existing = browser.library.archivePresets.firstIndex { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
        let preset = ArchivePreset(id: existing.map { browser.library.archivePresets[$0].id } ?? UUID(), name: name,
                                  format: format, target: LocationReference(url), includeHidden: includeHidden)
        if let existing { browser.library.archivePresets[existing] = preset }
        else { browser.library.archivePresets.append(preset) }
        presetID = preset.id
    }

    private func submit() {
        guard canStart else { return }
        let work: ArchiveTask.Work
        if request.extracting { work = .extract }
        else if let outputName { work = .create(name: outputName, format: format, includeHidden: includeHidden) }
        else { return }
        browser.operations.enqueue(ArchiveTask(work: work, sources: request.sources,
                                               password: request.extracting || format == .encryptedZIP ? password : ""),
                                   target: target)
        dismiss()
    }
}
