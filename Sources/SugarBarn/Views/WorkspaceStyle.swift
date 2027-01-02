import SwiftUI

enum WorkspaceStyle: String, CaseIterable, Codable {
    case macOS, fluent

    var title: String {
        switch self {
        case .macOS: "MacOS"
        case .fluent: "Windows Fluent UI"
        }
    }
}

enum TabBarUnderline: String, CaseIterable, Codable {
    case none, everyRow, lastRow

    var title: String {
        switch self {
        case .none: "无"
        case .everyRow: "每行"
        case .lastRow: "最后一行"
        }
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        // The old switch drew one line along the bottom of the entire bar.
        if let enabled = try? value.decode(Bool.self) {
            self = enabled ? .lastRow : .none
            return
        }
        let name = try value.decode(String.self)
        guard let mode = Self(rawValue: name) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "未知的页签下划线选项 \(name)")
        }
        self = mode
    }
}

private struct WorkspaceStyleKey: EnvironmentKey {
    static let defaultValue = WorkspaceStyle.macOS
}

extension EnvironmentValues {
    var workspaceStyle: WorkspaceStyle {
        get { self[WorkspaceStyleKey.self] }
        set { self[WorkspaceStyleKey.self] = newValue }
    }
}

// Keep the split views, their dividers and their AppKit children in place.
// Cover the four corners instead of masking the entire scrolling surface.
struct WorkspaceBorder: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        CornerFill().fill(theme.windowColor, style: FillStyle(eoFill: true))
            .overlay {
                shape.strokeBorder(contrast == .increased ? .primary : theme.borderColor, lineWidth: 1 / scale)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private struct CornerFill: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path(rect)
            path.addPath(RoundedRectangle(cornerRadius: 8).path(in: rect))
            return path
        }
    }
}

struct WorkspaceFieldStyle: ViewModifier {
    @Environment(\.workspaceStyle) private var style
    @Environment(\.appTheme) private var theme
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast
    let focused: Bool

    func body(content: Content) -> some View {
        let fluent = style == .fluent
        let shape = RoundedRectangle(cornerRadius: fluent ? 4 : 6)
        content
            .background(theme.surfaceColor, in: shape)
            .overlay {
                shape.strokeBorder(fluent && contrast == .increased ? .primary : theme.borderColor,
                                   lineWidth: fluent ? 1 / scale : 1)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) {
                if fluent {
                    Capsule()
                        .fill(focused ? theme.accentColor : Color.primary.opacity(0.22))
                        .frame(height: focused ? 2 : 1 / scale)
                        .padding(.horizontal, 2)
                        .allowsHitTesting(false)
                }
            }
    }
}

// Draw only behind the label so the text and icon do not cast shadows.
struct FluentModeBackground: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let selected: Bool
    let hovered: Bool
    let markerWidth: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4)
        let border = contrast == .increased ? Color.primary : theme.borderColor
        shape.fill(selected ? theme.surfaceColor : hovered ? .primary.opacity(0.08) : .clear)
            .shadow(color: .black.opacity(selected ? 0.12 : 0), radius: 1.5, y: 1)
            .overlay {
                if selected { shape.strokeBorder(border, lineWidth: 1 / scale) }
            }
            .overlay(alignment: .bottom) {
                if selected {
                    Capsule().fill(theme.accentColor).frame(width: markerWidth, height: 2)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: hovered)
            .allowsHitTesting(false)
    }
}

struct NavigationRowStyle: ViewModifier {
    @Environment(\.workspaceStyle) private var style
    @Environment(\.appTheme) private var theme
    @State private var hovered = false
    let selected: Bool
    var radius: CGFloat = 6

    func body(content: Content) -> some View {
        let fluent = style == .fluent
        content
            .background(selected ? theme.selectionColor() : fluent && hovered ? .primary.opacity(0.07) : .clear,
                        in: RoundedRectangle(cornerRadius: fluent ? 4 : radius))
            .overlay(alignment: .leading) {
                if fluent && selected {
                    Capsule().fill(theme.accentColor).frame(width: 3, height: 14).allowsHitTesting(false)
                }
            }
            .onHover { if fluent { hovered = $0 } }
    }
}
