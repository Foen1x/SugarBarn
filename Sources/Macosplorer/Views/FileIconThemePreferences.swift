import SwiftUI

struct FileIconThemePreferences: View {
    @Bindable private var library = Library.shared
    private let store = FileIconThemeStore.shared
    @State private var sheet: ThemeDownloadSheet.Mode?
    @State private var error: String?
    @State private var removal: FileIconTheme?

    private var selected: FileIconTheme { store.selection(library.settings.selectedFileIconTheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("主题", selection: Binding(
                get: { selected }, set: { library.settings.fileIconTheme = $0 }
            )) {
                ForEach(store.options) { option in
                    Text(option == .system ? "macOS 系统图标" : store.theme(option)?.manifest.title ?? option.rawValue)
                        .tag(option)
                }
            }
            ThemeIconPreview(theme: selected, revision: store.revision)
            HStack {
                Button("获取更多主题…") { sheet = .catalog }.settingsShortcut(.browseFileIconThemes)
                Button("从 GitHub 导入…") { sheet = .github }.settingsShortcut(.importFileIconTheme)
                Spacer()
                if let installed = store.installed[selected] {
                    Button("检查更新…") { sheet = .update(installed) }.settingsShortcut(.updateFileIconTheme)
                    Button("移除…", role: .destructive) { removal = selected }.settingsShortcut(.removeFileIconTheme)
                }
            }
        }
        .sheet(item: $sheet) { ThemeDownloadSheet(mode: $0) }
        .confirmationDialog("移除当前图标主题？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        )) {
            Button("移除主题", role: .destructive) {
                guard let id = removal else { return }
                do {
                    try store.remove(id)
                    if library.settings.selectedFileIconTheme == id { library.settings.fileIconTheme = .vscodeIcons }
                } catch {
                    self.error = error.localizedDescription
                }
                removal = nil
            }
        } message: { Text("移除后将使用默认的 vscode-icons。") }
        .alert("无法移除图标主题", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("好", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }
}

struct ThemeIconPreview: View {
    @Environment(\.colorScheme) private var colorScheme
    var theme = FileIconTheme.system
    var revision = 0
    var package: FileIconThemePackage?

    private let samples = ["Folder", "src", "README.md", "main.swift", "document.pdf", "photo.png", "archive.zip"]

    var body: some View {
        HStack(spacing: 12) {
            ForEach(samples, id: \.self) { name in
                let folder = name == "Folder" || name == "src"
                let light = colorScheme == .light
                VStack(spacing: 5) {
                    Image(nsImage: image(name, folder: folder, light: light))
                        .resizable().scaledToFit().frame(width: 26, height: 26)
                        .accessibilityHidden(true)
                    Text(name == "Folder" ? "文件夹" : name)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .id(revision)
    }

    private func image(_ name: String, folder: Bool, light: Bool) -> NSImage {
        if let package {
            return package.artwork(for: name, directory: folder, lightMode: light)
                ?? IconCache.icon(path: name, directory: folder, theme: .system, light: light)
        }
        return IconCache.icon(path: name, directory: folder, theme: theme, light: light)
    }
}
