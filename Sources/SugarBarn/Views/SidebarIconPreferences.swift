import SwiftUI

struct SidebarIconPreferences: View {
    @Bindable private var library = Library.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var editingItem: SidebarIconItem?

    private var fileTheme: FileIconTheme {
        FileIconThemeStore.shared.selection(library.settings.selectedFileIconTheme)
    }

    var body: some View {
        let fileTheme = fileTheme
        ForEach(library.settings.orderedSidebarSections, id: \.self) { section in
            let items = library.sidebarIconItems(in: section)
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(section.title)
                        .font(.subheadline.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    ForEach(items) { item in
                        HStack {
                            Label {
                                Text(item.name).lineLimit(1)
                            } icon: {
                                preview(for: item, theme: fileTheme)
                            }
                            Spacer()
                            Button("选择图标…") { editingItem = item }
                                .accessibilityLabel("为\(item.name)选择图标")
                            Button("恢复默认") { library.settings.setSidebarIcon(nil, for: item.id, theme: fileTheme) }
                                .accessibilityLabel("恢复\(item.name)的默认图标")
                                .disabled(library.settings.sidebarIcon(for: item.id, theme: fileTheme) == nil)
                        }
                    }
                }
            }
        }
        .sheet(item: $editingItem) { item in
            let themeName = FileIconThemeStore.shared.theme(fileTheme)?.manifest.title
                ?? (fileTheme == .system ? "macOS 系统图标" : fileTheme.rawValue)
            SidebarThemeIconPicker(title: item.name, themeName: themeName, fileTheme: fileTheme,
                                   choices: SidebarThemeIcon.choices(for: fileTheme),
                                   selected: library.settings.sidebarIcon(for: item.id, theme: fileTheme)) { icon in
                library.settings.setSidebarIcon(icon, for: item.id, theme: fileTheme)
            }
        }
    }

    @ViewBuilder
    private func preview(for item: SidebarIconItem, theme: FileIconTheme) -> some View {
        if let image = library.settings.sidebarIconImage(for: item.id, theme: theme, light: colorScheme == .light) {
            Image(nsImage: image).resizable().scaledToFit().frame(width: 16, height: 16).accessibilityHidden(true)
        } else if let folder = item.folder {
            NavigationFolderIcon(url: folder, fileTheme: theme,
                                 personalized: item.personalized, symbol: item.symbol)
        } else {
            Image(systemName: item.symbol).frame(width: 16, height: 16).accessibilityHidden(true)
        }
    }
}

private struct SidebarThemeIconPicker: View {
    let title: String
    let themeName: String
    let fileTheme: FileIconTheme
    let choices: [SidebarThemeIcon]
    let selected: String?
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var theme
    @FocusState private var searchFocused: Bool
    @State private var query = ""

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = search.isEmpty ? choices : choices.filter {
            $0.title.localizedStandardContains(search) || $0.id.localizedStandardContains(search)
        }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("为「\(title)」选择图标").font(.headline)
                Spacer()
                Text(themeName).font(.subheadline).foregroundStyle(.secondary)
            }
            TextField("搜索图标", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
            if choices.isEmpty {
                ContentUnavailableView("当前主题没有可选择的图标", systemImage: "folder")
            } else if matches.isEmpty {
                ContentUnavailableView("找不到图标", systemImage: "magnifyingglass")
            } else {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 5), spacing: 6) {
                        ForEach(matches) { icon in
                            iconButton(icon)
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 510, height: 410)
        .onAppear { searchFocused = true }
    }

    @ViewBuilder
    private func iconButton(_ icon: SidebarThemeIcon) -> some View {
        if let image = SidebarThemeIcon.image(for: icon.id, theme: fileTheme, light: colorScheme == .light) {
            Button {
                choose(icon.id)
                dismiss()
            } label: {
                VStack(spacing: 4) {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 28, height: 28).accessibilityHidden(true)
                    Text(icon.title).font(.caption).lineLimit(1)
                }
                .padding(.horizontal, 3)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(selected == icon.id ? theme.selectionColor() : .clear,
                            in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(AppButtonStyle.plain)
            .help(icon.title)
            .accessibilityLabel(icon.title)
            .accessibilityAddTraits(selected == icon.id ? .isSelected : [])
        }
    }
}
