import SwiftUI
import FileCore

struct ThemeDownloadSheet: View {
    enum Mode: Identifiable {
        case catalog, github, update(FileIconThemeStore.Theme)

        var id: String {
            switch self {
            case .catalog: "catalog"
            case .github: "github"
            case .update(let theme): "update:" + theme.id.rawValue
            }
        }

        var title: String {
            switch self {
            case .catalog: "获取更多主题"
            case .github: "从 GitHub 导入"
            case .update: "检查主题更新"
            }
        }
    }

    private struct Request: Equatable {
        var url: URL
        var entryID: FileIconTheme?
        var updateID: FileIconTheme?
        var officialUpdate = false
    }

    @Environment(\.dismiss) private var dismiss
    private let store = FileIconThemeStore.shared
    let mode: Mode
    @State private var catalog: [FileIconThemeCatalog.Entry] = FileIconThemeDownloads.bundledCatalog()
    @State private var catalogLoading = false
    @State private var catalogAttempt = 0
    @State private var request: Request?
    @State private var package: FileIconThemePackage?
    @State private var link = ""
    @State private var error: String?
    @State private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(mode.title).font(.headline)
            switch mode {
            case .catalog: directory
            case .github:
                HStack {
                    TextField("GitHub Release 主题包下载链接", text: $link)
                        .onSubmit { importLink() }
                    Button("下载并预览", action: importLink)
                        .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .disabled(request != nil)
            case .update(let theme):
                Text(theme.manifest.title + " · " + theme.manifest.version).foregroundStyle(.secondary)
                if request == nil && package == nil && status == nil {
                    Button("检查更新") { checkUpdate(theme) }.disabled(catalogLoading)
                }
            }
            if catalogLoading || request != nil { ProgressView().controlSize(.small) }
            if let package {
                VStack(alignment: .leading, spacing: 8) {
                    Text(package.manifest.title).font(.headline)
                    Text("\(package.manifest.author) · \(package.manifest.version)").foregroundStyle(.secondary)
                    ThemeIconPreview(package: package)
                    Link("查看下载来源", destination: package.origin)
                    Button(store.theme(package.manifest.id) == nil ? "安装主题" : "安装更新") { install(package) }
                        .buttonStyle(AppButtonStyle.prominent)
                }
            }
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if let status { Text(status).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 600)
        .task(id: catalogAttempt) {
            if case .catalog = mode { await loadCatalog() }
            if case .update(let theme) = mode { checkUpdate(theme) }
        }
        .task(id: request) {
            if let request { await prepare(request) }
        }
    }

    private var directory: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !catalog.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(catalog) { entry in
                            let current = store.theme(entry.id)
                            let actionable = current.map { entry.manifest.newer(than: $0.manifest) } ?? true
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.manifest.title)
                                    Text("\(entry.manifest.author) · \(entry.manifest.version)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if actionable {
                                    Button(current == nil ? "预览" : "预览更新") {
                                        start(Request(url: entry.download, entryID: entry.id))
                                    }
                                    .disabled(request != nil)
                                } else {
                                    Text(current?.origin == nil ? "内置" : "已安装").foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 6)
                            Divider()
                        }
                    }
                }
                .frame(height: 225)
            } else if !catalogLoading, error == nil {
                Text("目录暂无可下载主题。").foregroundStyle(.secondary)
            }
            Button("刷新目录") { catalogAttempt += 1 }.disabled(catalogLoading || request != nil)
        }
    }

    private func loadCatalog() async {
        catalogLoading = true
        error = nil
        defer { catalogLoading = false }
        do { catalog = try await FileIconThemeDownloads.catalog() }
        catch where !Task.isCancelled { self.error = "在线目录更新失败。\(error.localizedDescription)" }
        catch {}
    }

    private func importLink() {
        do { start(Request(url: try FileIconThemeOrigin.releaseURL(link))) }
        catch { self.error = error.localizedDescription }
    }

    private func checkUpdate(_ theme: FileIconThemeStore.Theme) {
        guard let origin = theme.origin, let url = origin.latest else { return }
        // The curated directory uses a stable release tag rather than the application's latest release.
        let official = FileIconThemeOrigin(download: FileIconThemeDownloads.officialAssetURL(theme.id))
        let usesCatalog = origin.matches(official)
        start(Request(url: usesCatalog ? official.download : url, updateID: theme.id, officialUpdate: usesCatalog))
    }

    private func start(_ value: Request) {
        error = nil
        status = nil
        package = nil
        request = value
    }

    private func prepare(_ value: Request) async {
        defer { if request == value { request = nil } }
        do {
            var entry = catalog.first { $0.id == value.entryID }
            if let id = value.updateID, value.officialUpdate {
                entry = try await FileIconThemeDownloads.catalog().first { $0.id == id }
                guard entry != nil else { throw FileProblem("官方目录中暂时没有此主题。") }
            }
            let candidate = try await FileIconThemeDownloads.prepare(from: entry?.download ?? value.url, entry: entry)
            try Task.checkCancellation()
            if let id = value.updateID, candidate.manifest.id != id {
                throw FileProblem("更新包的主题标识与已安装主题不同。")
            }
            if let current = store.theme(candidate.manifest.id), !candidate.manifest.newer(than: current.manifest) {
                status = "已安装此版本或更高版本。"
            } else {
                package = candidate
            }
        } catch where !Task.isCancelled { self.error = error.localizedDescription }
        catch {}
    }

    private func install(_ candidate: FileIconThemePackage) {
        do {
            try store.install(candidate)
            package = nil
            status = "已安装 \(candidate.manifest.title)。"
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
