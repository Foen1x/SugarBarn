import AppKit
import FileCore
import SwiftUI

struct LegacySCPSheet: View {
    let mapping: RemoteMapping
    @Environment(\.dismiss) private var dismiss
    @State private var upload = false
    @State private var remote = ""
    @State private var local: URL?
    @State private var issue: String?
    @State private var preparation: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("旧 SCP · 传输已知路径").font(.title2)
            Text(mapping.name).foregroundStyle(.secondary)
            Picker("方向", selection: $upload) {
                Text("下载到本机").tag(false)
                if !mapping.readOnly { Text("上传副本").tag(true) }
            }.pickerStyle(.segmented).disabled(preparation != nil)
            .onChange(of: upload) { _, _ in local = nil }
            TextField("远程文件的完整绝对路径", text: $remote).disabled(preparation != nil)
            LabeledContent(upload ? "本机来源" : "本机目标目录") {
                Button(local?.path ?? "选择…", action: choose).disabled(preparation != nil)
            }
            if let local, let path = try? RemotePath(remote) {
                Text(upload ? local.path + " → " + path.absolute : path.absolute + " → " + local.appendingPathComponent(path.name).path)
                    .font(.caption).textSelection(.enabled)
            }
            Text("此模式只传输已知文件路径。目录浏览、系统挂载和续传不可用。")
                .font(.caption).foregroundStyle(.secondary)
            if let issue { Text(issue).foregroundStyle(.red) }
            HStack {
                if preparation != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { preparation?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Button("加入任务中心", action: enqueue).keyboardShortcut(.defaultAction)
                    .disabled(local == nil || remote.isEmpty || preparation != nil)
            }
        }.padding(20).frame(width: 660)
            .onDisappear { preparation?.cancel() }
    }

    private func choose() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = upload
        picker.canChooseDirectories = !upload
        if picker.runModal() == .OK { local = picker.url }
    }

    private func enqueue() {
        guard preparation == nil, let local,
              let connection = Library.shared.sshConnections.first(where: { $0.id == mapping.connectionID }) else { return }
        let upload = upload
        do {
            let path = try RemotePath(remote)
            guard path != mapping.remoteRoot, path.relative(to: mapping.remoteRoot) != nil, let parent = path.parent(),
                  mapping.enabled, !upload || !mapping.readOnly else { throw FileProblem("请选择映射中的远程文件。") }
            let localParent = upload ? local.deletingLastPathComponent() : local
            let identity = try FileIdentity(localParent, follow: true)
            guard identity.directory else { throw FileProblem("本机位置不是目录。") }
            let source = upload ? try FileIdentity(local) : nil
            if let source, source.mode & 0o170000 != 0o100000 { throw FileProblem("请选择要上传的普通文件。") }
            let localReference = LocationReference(local)
            let cancel = CancellationFlag()
            issue = nil
            preparation = Task {
                defer { preparation = nil }
                do {
                    let endpoint = try await withTaskCancellationHandler {
                        try await Task.detached { try connection.resolve(cancel: cancel) }.value
                    } onCancel: { cancel.cancel() }
                    try Task.checkCancellation()
                    guard Library.shared.remoteMappings.contains(mapping), Library.shared.sshConnections.contains(connection) else {
                        throw FileProblem("映射或 SSH 连接已变更。")
                    }
                    if let source, try !FileIdentity(local).sameObject(as: source) {
                        throw FileProblem("本机来源已变更，请重新选择文件。")
                    }
                    let task = RemoteFileTask(mappingID: mapping.id, connectionID: mapping.connectionID, connectionPeer: endpoint.peer,
                        mappingRoot: mapping.remoteRoot, direction: upload ? .upload : .download, kind: .copy,
                        local: localReference, localDirectory: identity, remote: path,
                        scope: RemoteLocation(mappingID: mapping.id, path: parent), legacy: true, localSourceVersion: source)
                    try RemoteTransfers.shared.add([task])
                    dismiss()
                } catch {
                    if !Task.isCancelled && !(error is CancellationError) { issue = error.localizedDescription }
                }
            }
        } catch { issue = error.localizedDescription }
    }
}
