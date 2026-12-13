import SwiftUI

enum AppButtonStyle: PrimitiveButtonStyle {
    case automatic, plain, borderless, link, prominent

    func makeBody(configuration: Configuration) -> some View {
        ThemedButton(configuration: configuration, style: self)
    }

    private struct ThemedButton: View {
        let configuration: PrimitiveButtonStyleConfiguration
        let style: AppButtonStyle
        @Environment(\.appTheme) private var theme

        var body: some View {
            if let palette = theme.palette {
                Button(configuration).buttonStyle(PaletteStyle(style: style, theme: theme, palette: palette))
            } else {
                switch style {
                case .automatic: Button(configuration).buttonStyle(.automatic)
                case .plain: Button(configuration).buttonStyle(.plain)
                case .borderless: Button(configuration).buttonStyle(.borderless)
                case .link: Button(configuration).buttonStyle(.link)
                case .prominent: Button(configuration).buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private struct PaletteStyle: ButtonStyle {
        let style: AppButtonStyle
        let theme: AppTheme
        let palette: ThemePalette
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false

        func makeBody(configuration: Configuration) -> some View {
            let bordered = style == .automatic || style == .prominent
            let prominent = style == .prominent
            let dark = theme.colorScheme == .dark
            let destructive = configuration.role == .destructive
            let foreground: Color = if prominent {
                dark && !destructive ? theme.windowColor : .white
            } else {
                destructive ? Color(nsColor: .systemRed) : theme.buttonColor
            }
            let fill: Color = if prominent {
                destructive ? Color(nsColor: .systemRed) : dark ? theme.accentColor : theme.buttonColor
            } else if bordered {
                theme.controlColor
            } else {
                .clear
            }
            let highlight = configuration.isPressed ? 0.17 : hovering ? 0.09 : 0
            let shape = RoundedRectangle(cornerRadius: 5)

            configuration.label
                .foregroundStyle(foreground)
                .padding(.horizontal, bordered ? 10 : 0)
                .padding(.vertical, bordered ? 4 : 0)
                .background {
                    shape.fill(fill)
                        .overlay { shape.fill((prominent ? foreground : theme.accentColor).opacity(highlight)) }
                }
                .overlay {
                    if bordered && !prominent {
                        shape.strokeBorder(Color(nsColor: palette.border)).allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .opacity(enabled ? 1 : 0.52)
                .onHover { hovering = enabled && $0 }
        }
    }
}
