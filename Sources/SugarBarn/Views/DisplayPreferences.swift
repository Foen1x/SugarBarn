import SwiftUI

struct DisplayPreferences: View {
    @Bindable private var library = Library.shared
    @Environment(\.appTheme) private var theme

    var body: some View {
        Form {
            Section {
                Picker("风格", selection: Binding(
                    get: { library.settings.selectedWorkspaceStyle },
                    set: { library.settings.workspaceStyle = $0 }
                )) {
                    ForEach(WorkspaceStyle.allCases, id: \.self) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.menu)
            }
            Section("界面皮肤") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 8) {
                    ForEach(AppTheme.allCases) { option in
                        themeButton(option)
                    }
                }
            }
            Section("应用图标") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 5), spacing: 8) {
                    ForEach(AppIcon.allCases) { icon in
                        let selected = library.settings.selectedAppIcon == icon
                        Button {
                            library.settings.appIcon = icon
                        } label: {
                            VStack(spacing: 5) {
                                if let image = icon.image {
                                    Image(nsImage: image)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 72, height: 72)
                                }
                                Text(icon.title).font(.callout)
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .font(.callout)
                                    .foregroundStyle(selected ? AnyShapeStyle(theme.accentColor) : AnyShapeStyle(.tertiary))
                            }
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity)
                            .background(selected ? theme.selectionColor(fallbackOpacity: 0.1) : .clear,
                                        in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(AppButtonStyle.plain)
                        .accessibilityLabel(icon.title)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            Section("文件图标主题") {
                FileIconThemePreferences()
            }
            Section("侧栏图标") {
                SidebarIconPreferences()
            }
            Section {
                Picker("页签下划线", selection: Binding(
                    get: { library.settings.selectedTabBarUnderline },
                    set: { library.settings.tabBarUnderline = $0 }
                )) {
                    ForEach(TabBarUnderline.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.menu)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(theme == .standard ? .automatic : .hidden)
        .background(theme.windowColor)
    }

    private func themeButton(_ option: AppTheme) -> some View {
        let selected = library.settings.selectedTheme == option
        return Button {
            library.settings.theme = option
        } label: {
            HStack(spacing: 9) {
                ThemeSwatch(theme: option)
                Text(option.title).font(.callout)
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? theme.accentColor : .secondary.opacity(0.6))
            }
            .padding(8)
            .background(selected ? theme.selectionColor(fallbackOpacity: 0.1) : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? theme.accentColor.opacity(0.65) : theme.borderColor)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(AppButtonStyle.plain)
        .accessibilityLabel(option.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ThemeSwatch: View {
    let theme: AppTheme

    var body: some View {
        VStack(spacing: 0) {
            theme.controlColor.frame(height: 8)
                .overlay(alignment: .leading) {
                    Circle().fill(theme.detailColor).frame(width: 4).padding(.leading, 5)
                }
            HStack(spacing: 0) {
                Rectangle().fill(theme.sidebarBackground).frame(width: 17)
                theme.surfaceColor.overlay(alignment: .leading) {
                    VStack(alignment: .leading, spacing: 3) {
                        Capsule().fill(theme.accentColor).frame(width: 23, height: 4)
                        Capsule().fill(theme.borderColor).frame(width: 16, height: 3)
                    }.padding(.leading, 5)
                }
            }
        }
        .frame(width: 56, height: 37)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(theme.borderColor))
        .accessibilityHidden(true)
    }
}
