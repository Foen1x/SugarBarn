import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ConfigurationBackupPreferences: View {
    let library: Library

    @State private var pendingImport: URL?
    @State private var confirmingImport = false
    @State private var result: String?
    @State private var notices: [String] = []
    @State private var failed = false

    private static let toml = UTType(filenameExtension: "toml") ?? .plainText

    var body: some View {
        Section("配置备份") {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Button("导出配置…", action: exportConfiguration)
                    Button("导入配置…", action: chooseConfiguration)
                }
                if let result {
                    Text(result)
                        .foregroundStyle(failed ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                }
                if !notices.isEmpty {
                    DisclosureGroup("查看导入详情（\(notices.count)）") {
                        Text(notices.joined(separator: "\n"))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .alert("导入配置？", isPresented: $confirmingImport, presenting: pendingImport) { url in
            Button("导入") { importConfiguration(from: url) }
            Button("取消", role: .cancel) { pendingImport = nil }
        } message: { url in
            Text("「\(url.lastPathComponent)」中的配置项将覆盖当前设置。")
        }
    }

    private func exportConfiguration() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [Self.toml]
        panel.nameFieldStringValue = (ConfigurationBackup.filename() as NSString).deletingPathExtension
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setResult {
            try library.configurationBackup().encoded().write(to: url, options: .atomic)
            return ("已导出到「\(url.lastPathComponent)」。", [])
        }
    }

    private func chooseConfiguration() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [Self.toml]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pendingImport = url
        confirmingImport = true
    }

    private func importConfiguration(from url: URL) {
        pendingImport = nil
        setResult {
            let data = try Data(contentsOf: url)
            let notices = try library.restoreConfiguration(data)
            return ("已导入「\(url.lastPathComponent)」。", notices)
        }
    }

    private func setResult(_ operation: () throws -> (String, [String])) {
        do {
            (result, notices) = try operation()
            failed = false
        } catch {
            result = error.localizedDescription
            notices = []
            failed = true
        }
    }
}
