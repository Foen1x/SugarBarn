import AppKit
import FileCore
import SwiftUI

struct Sidebar: View {
    let browser: Browser
    @FocusState private var navigationFocused: Bool

    var body: some View {
        let _ = browser.library.volumeRevision
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                row("主页", icon: "house", selected: browser.pane.isHome) { browser.navigate(nil) }
                section("快速访问")
                ForEach(browser.library.standardDirectories, id: \.0) { title, url, icon in
                    row(title, icon: icon, selected: browser.pane.directory?.path == url.path) { browser.go(url) }
                        .modifier(SidebarDirectoryMenu(browser: browser, url: url))
                }
                ForEach(browser.library.pins) { pin in
                    locationRow(pin, icon: "pin")
                        .contextMenu {
                            if let url = pin.availableURL { directoryActions(url) }
                            Button("上移") { movePin(pin, by: -1) }.disabled(!canMovePin(pin, by: -1))
                            Button("下移") { movePin(pin, by: 1) }.disabled(!canMovePin(pin, by: 1))
                            Button("取消固定") { browser.library.pins.removeAll { $0.id == pin.id } }
                        }
                }
                section("目录树")
                TreeBranch(url: FileManager.default.homeDirectoryForCurrentUser, treeRoot: true, browser: browser)
                ForEach(browser.library.knownVolumes) { volume in
                    if let root = volume.availableURL {
                        TreeBranch(url: root, title: volume.volume?.name ?? volume.name, browser: browser)
                    }
                }
                section("位置")
                ForEach(browser.library.knownVolumes) { volume in
                    locationRow(volume, title: volume.volume?.name ?? volume.name, icon: "externaldrive")
                        .contextMenu {
                            if let url = volume.availableURL {
                                directoryActions(url)
                                if url.path != "/" {
                                    let reference = FileReference(url, follow: true)
                                    Button("推出") { eject(reference) }
                                }
                            } else {
                                Button("检查连接") { browser.openLocation(volume) }
                            }
                        }
                }
            }
            .padding(10)
        }
        .focusSection()
        .background(.regularMaterial)
        .accessibilityLabel("文件导航")
        .onChange(of: browser.sidebarFocus) { _, _ in navigationFocused = true }
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 13).padding(.bottom, 3).padding(.leading, 9)
    }

    private func row(_ title: String, icon: String, selected: Bool, detail: String? = nil,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
            } icon: {
                Image(systemName: icon).foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(width: 16)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .focusable()
        .modifier(SidebarInitialFocus(active: title == "主页", focus: $navigationFocused))
        .onKeyPress(.rightArrow) { browser.focus(.files); return .handled }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func locationRow(_ item: LocationReference, title: String? = nil, icon: String) -> some View {
        let url = item.availableURL
        return row(title ?? item.name, icon: icon, selected: url?.path != nil && browser.pane.directory?.path == url?.path,
                   detail: url == nil ? "\(item.volume?.name ?? item.name) · 离线" : nil) {
            browser.openLocation(item)
        }
        .help(item.url.path)
    }

    @ViewBuilder
    private func directoryActions(_ url: URL) -> some View {
        SidebarDirectoryMenu(browser: browser, url: url).actions
    }

    private func canMovePin(_ pin: LocationReference, by delta: Int) -> Bool {
        guard let index = browser.library.pins.firstIndex(where: { $0.id == pin.id }) else { return false }
        return browser.library.pins.indices.contains(index + delta)
    }

    private func movePin(_ pin: LocationReference, by delta: Int) {
        guard canMovePin(pin, by: delta), let index = browser.library.pins.firstIndex(where: { $0.id == pin.id }) else { return }
        browser.library.pins.swapAt(index, index + delta)
    }

    private func eject(_ reference: FileReference) {
        do {
            let url = try reference.resolve()
            let volume = try VolumeReference(url)
            let jobs = browser.operations.activeTransfers(on: volume)
            if !jobs.isEmpty {
                let list = jobs.map { "\($0.kind.title) \($0.items.count) 项 → \($0.target.name)" }.joined(separator: "\n")
                showError("「\(volume.name)」仍有传输任务", "\(list)\n\n请等待任务结束，或在任务中心取消后再推出。")
                return
            }
            try NSWorkspace.shared.unmountAndEjectDevice(at: url)
        } catch { showError("无法推出磁盘", error.localizedDescription) }
    }
}

private struct SidebarDirectoryMenu: ViewModifier {
    let browser: Browser
    let url: URL

    private var commands: [FileCommand] {
        browser.directoryCommands(url, at: browser.pane)
    }

    @ViewBuilder var actions: some View {
        let reference = FileReference(url, follow: true)
        ForEach(commands, id: \.title) { command in
            Button(command.menuTitle, action: command.validating([reference]).perform).disabled(!command.enabled)
        }
        Menu("更多") {
            ForEach(browser.directoryDetails(url), id: \.title) { command in
                Button(command.menuTitle, action: command.validating([reference]).perform).disabled(!command.enabled)
            }
        }
    }

    func body(content: Content) -> some View {
        content.contextMenu { actions }
            .modifier(KeyboardContextMenu {
                let reference = FileReference(url, follow: true)
                return commandMenu(commands.map { $0.validating([reference]) },
                                   more: browser.directoryDetails(url).map { $0.validating([reference]) })
            })
    }
}

private struct TreeBranch: View {
    let url: URL
    var treeRoot = false
    var title: String?
    let browser: Browser
    @State private var expanded = false
    @State private var children: [FileEntry] = []
    @State private var error: String?
    @State private var loading = false
    @State private var revision = 0
    @State private var watcher: DirectoryEvents?

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if loading { ProgressView().controlSize(.small).padding(4) }
            if error != nil {
                Button("选择位置授权…") { browser.grantLocation() }
                    .font(.caption).help(error ?? "")
            }
            ForEach(children) { item in TreeBranch(url: item.url, browser: browser) }
        } label: {
            Button { browser.go(url) } label: {
                Label(title ?? (treeRoot ? "个人目录" : url.lastPathComponent), systemImage: "folder")
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .focusable()
            .help(url.path)
            .modifier(SidebarDirectoryMenu(browser: browser, url: url))
        }
        .padding(.vertical, 3).padding(.leading, 4)
        .onChange(of: expanded) { _, value in
            watcher = value ? DirectoryEvents(path: url.path) { revision += 1 } : nil
        }
        .task(id: TreeQuery(expanded: expanded, hidden: browser.settings.hidden, revision: revision)) {
            guard expanded else { return }
            if children.isEmpty { loading = true }
            defer { loading = false }
            let url = url
            let hidden = browser.settings.hidden
            let result = await Task.detached(priority: .userInitiated) {
                Result { try DirectoryReader.entries(in: url, showHidden: hidden).filter(\.browsable) }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let entries):
                children = DirectorySort.name.order(entries, ascending: true)
                error = nil
            case .failure(let problem):
                children = []
                error = problem.localizedDescription
            }
        }
    }

    private struct TreeQuery: Equatable {
        let expanded: Bool
        let hidden: Bool
        let revision: Int
    }
}

private struct SidebarInitialFocus: ViewModifier {
    let active: Bool
    let focus: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if active { content.focused(focus) } else { content }
    }
}
