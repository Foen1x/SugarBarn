import SwiftUI

struct NavigationFolderIcon: View {
    static let side: CGFloat = 16

    let url: URL
    let fileTheme: FileIconTheme
    var personalized = true
    var symbol: String? = nil
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let _ = FileIconThemeStore.shared.revision
        let light = colorScheme == .light
        let specific = personalized ? IconCache.navigationFolder(path: url.path, aliases: Self.aliases(for: symbol), theme: fileTheme, light: light) : nil
        let image = specific ?? IconCache.genericFolder(theme: fileTheme, light: light)
        Image(nsImage: image)
            .resizable()
            .scaledToFit()
            .frame(width: Self.side, height: Self.side)
            .overlay(alignment: .bottomTrailing) {
                if personalized, specific == nil, let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 6, weight: .semibold))
                        .foregroundStyle(appTheme.buttonColor)
                        .frame(width: 9, height: 9)
                        .background(appTheme.surfaceColor, in: Circle())
                        .offset(x: 1, y: 1)
                }
            }
            .accessibilityHidden(true)
    }

    static func aliases(for symbol: String?) -> [String] {
        switch symbol {
        case "house": ["home", "user", "users"]
        case "desktopcomputer": ["desktop"]
        case "arrow.down.circle": ["downloads", "download"]
        case "doc": ["documents", "docs", "document"]
        case "icloud": ["icloud", "cloud"]
        case "internaldrive", "externaldrive": ["volumes", "drive", "disk"]
        case "network": ["network", "cloud"]
        default: []
        }
    }
}
