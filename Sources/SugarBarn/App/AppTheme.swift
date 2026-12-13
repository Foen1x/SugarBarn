import AppKit
import SwiftUI

enum AppTheme: String, CaseIterable, Codable, Identifiable {
    case standard, spring, morningLight, sunshine, dusk, night

    var id: Self { self }

    var title: String {
        switch self {
        case .standard: "默认"
        case .spring: "春色"
        case .morningLight: "晨光"
        case .sunshine: "阳光"
        case .dusk: "暮色"
        case .night: "夜色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .standard: nil
        case .night: .dark
        default: .light
        }
    }

    var palette: ThemePalette? {
        switch self {
        case .standard: nil
        case .spring: Self.springPalette
        case .morningLight: Self.morningPalette
        case .sunshine: Self.sunshinePalette
        case .dusk: Self.duskPalette
        case .night: Self.nightPalette
        }
    }

    // sRGB equivalents of the Portal’s OKLCH colors, assigned to desktop surfaces.
    private static let springPalette = ThemePalette(
        window: 0xFAF9F4, surface: 0xFFFEFC, sidebar: 0xF4F5ED, chrome: 0xEBF2E7,
        text: 0x222C24, secondaryText: 0x666F64, accent: 0x06915F, detail: 0xBD9033,
        selection: 0xDFF1DF, border: 0xE1E3DA
    )
    private static let morningPalette = ThemePalette(
        window: 0xFDFEFF, surface: 0xFFFFFF, sidebar: 0xF1F7FB, chrome: 0xE9F1F8,
        text: 0x202D3A, secondaryText: 0x616D7A, accent: 0x0E89C4, detail: 0xE87F25,
        selection: 0xE1EFF9, border: 0xDDE5EB
    )
    private static let sunshinePalette = ThemePalette(
        window: 0xFFFFFF, surface: 0xFFFDFC, sidebar: 0xFEF5EF, chrome: 0xFCEFE7,
        text: 0x2A1F1C, secondaryText: 0x77645F, accent: 0xE34D00, detail: 0xD73C35,
        selection: 0xFFE4D3, border: 0xECDED8
    )
    private static let duskPalette = ThemePalette(
        window: 0xEAD5AF, surface: 0xF6EAD1, sidebar: 0xD7BD92, chrome: 0xEAD5AF,
        text: 0x0D2037, secondaryText: 0x3D5268, accent: 0x132E50, detail: 0x986A20,
        selection: 0xDFC28A, border: 0xBBA076
    )
    private static let nightPalette = ThemePalette(
        window: 0x0A111A, surface: 0x121A25, sidebar: 0x070C14, chrome: 0x192230,
        text: 0xE1E9EF, secondaryText: 0x89939E, accent: 0x11C98B, detail: 0xEEC55E,
        selection: 0x203747, border: 0x2C3846
    )

    var windowColor: Color { palette.map { Color(nsColor: $0.window) } ?? Color(nsColor: .windowBackgroundColor) }
    var surfaceColor: Color { palette.map { Color(nsColor: $0.surface) } ?? Color(nsColor: .textBackgroundColor) }
    var controlColor: Color { palette.map { Color(nsColor: $0.chrome) } ?? Color(nsColor: .controlBackgroundColor) }
    var accentColor: Color { palette.map { Color(nsColor: $0.accent) } ?? .accentColor }
    var buttonColor: Color { palette.map { Color(nsColor: $0.buttonText) } ?? .primary }
    var detailColor: Color { palette.map { Color(nsColor: $0.detail) } ?? .accentColor }
    var borderColor: Color { palette.map { Color(nsColor: $0.border) } ?? Color(nsColor: .separatorColor).opacity(0.5) }

    var sidebarBackground: AnyShapeStyle {
        palette.map { AnyShapeStyle(Color(nsColor: $0.sidebar)) } ?? AnyShapeStyle(.regularMaterial)
    }

    var chromeBackground: AnyShapeStyle {
        palette.map { AnyShapeStyle(Color(nsColor: $0.chrome)) } ?? AnyShapeStyle(.bar)
    }

    func selectionColor(fallbackOpacity: Double = 0.15) -> Color {
        palette.map { Color(nsColor: $0.selection) } ?? Color.accentColor.opacity(fallbackOpacity)
    }

    @MainActor
    func applyAppearance() {
        NSApp?.appearance = colorScheme.flatMap { NSAppearance(named: $0 == .dark ? .darkAqua : .aqua) }
    }
}

struct ThemePalette {
    let window: NSColor
    let surface: NSColor
    let sidebar: NSColor
    let chrome: NSColor
    let text: NSColor
    let secondaryText: NSColor
    let accent: NSColor
    let detail: NSColor
    let selection: NSColor
    let border: NSColor
    var buttonText: NSColor { text.blended(withFraction: 0.60, of: accent) ?? text }

    init(window: UInt32, surface: UInt32, sidebar: UInt32, chrome: UInt32, text: UInt32,
         secondaryText: UInt32, accent: UInt32, detail: UInt32, selection: UInt32, border: UInt32) {
        self.window = Self.color(window)
        self.surface = Self.color(surface)
        self.sidebar = Self.color(sidebar)
        self.chrome = Self.color(chrome)
        self.text = Self.color(text)
        self.secondaryText = Self.color(secondaryText)
        self.accent = Self.color(accent)
        self.detail = Self.color(detail)
        self.selection = Self.color(selection)
        self.border = Self.color(border)
    }

    private static func color(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
}

private struct AppThemeKey: EnvironmentKey {
    static let defaultValue = AppTheme.standard
}

extension EnvironmentValues {
    var appTheme: AppTheme {
        get { self[AppThemeKey.self] }
        set { self[AppThemeKey.self] = newValue }
    }
}

extension View {
    func appTheme(_ theme: AppTheme) -> some View {
        buttonStyle(AppButtonStyle.automatic)
            .environment(\.appTheme, theme)
            .tint(theme.palette.map { Color(nsColor: $0.accent) })
            .foregroundStyle(
                theme.palette.map { AnyShapeStyle(Color(nsColor: $0.text)) } ?? AnyShapeStyle(.primary),
                theme.palette.map { AnyShapeStyle(Color(nsColor: $0.secondaryText)) } ?? AnyShapeStyle(.secondary)
            )
            .preferredColorScheme(theme.colorScheme)
    }
}
