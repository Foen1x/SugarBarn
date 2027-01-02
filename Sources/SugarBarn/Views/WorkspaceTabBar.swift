import AppKit
import SwiftUI

struct WorkspaceTabLayout {
    static let titleWidth: CGFloat = 150
    static let controlWidth: CGFloat = 28
    static let edgePadding: CGFloat = 10
    static let spacing: CGFloat = 4
    static let rowHeight: CGFloat = 32

    let rows: [Range<Int>]

    var visible: Range<Int> {
        (rows.first?.lowerBound ?? 0)..<(rows.last?.upperBound ?? 0)
    }

    init(tabWidths: [CGFloat], activeIndex: Int?, width: CGFloat, maximumRows: Int) {
        let regularWidth = width - 2 * Self.edgePadding
        let topWidth = width - Self.titleWidth - Self.edgePadding - Self.controlWidth - 2 * Self.spacing
        var capacities = [topWidth] + Array(repeating: regularWidth, count: maximumRows - 1)

        func fit(from start: Int) -> [Range<Int>] {
            var rows: [Range<Int>] = []
            var index = start
            for capacity in capacities where index < tabWidths.count {
                var remaining = capacity
                let first = index
                while index < tabWidths.count {
                    let tabWidth = tabWidths[index] + (index == first ? 0 : Self.spacing)
                    guard tabWidth <= remaining else { break }
                    remaining -= tabWidth
                    index += 1
                }
                rows.append(first..<index)
            }
            while rows.last?.isEmpty == true { rows.removeLast() }
            return rows
        }

        let full = fit(from: 0)
        if (full.last?.upperBound ?? 0) == tabWidths.count {
            rows = full
            return
        }

        // Reserve space for the overflow menu and both navigation buttons before fitting again.
        capacities[0] -= 3 * (Self.controlWidth + Self.spacing)
        let leading = fit(from: 0)
        guard let activeIndex, activeIndex >= (leading.last?.upperBound ?? 0) else {
            rows = leading
            return
        }

        // Pack backwards from the active tab to keep as many preceding tabs in view as will fit.
        var start = activeIndex + 1
        for capacity in capacities.reversed() {
            var remaining = capacity
            let end = start
            while start > 0 {
                let tabWidth = tabWidths[start - 1] + (start == end ? 0 : Self.spacing)
                guard tabWidth <= remaining else { break }
                remaining -= tabWidth
                start -= 1
            }
        }
        rows = start <= activeIndex ? fit(from: start) : leading
    }
}

struct WorkspaceTabBar: View {
    let browser: Browser
    @Environment(\.appTheme) private var theme
    @Environment(\.workspaceStyle) private var style
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var width: CGFloat = 0

    private let tabLeading: CGFloat = 8
    private let tabTrailing: CGFloat = 2
    private let closeWidth: CGFloat = 24

    var body: some View {
        let tabs = browser.tabs
        let activeID = browser.activeID
        let layout = WorkspaceTabLayout(
            tabWidths: tabs.map { labelWidth($0) + tabLeading + tabTrailing + closeWidth + WorkspaceTabLayout.spacing },
            activeIndex: tabs.firstIndex { $0.id == activeID },
            width: width,
            maximumRows: browser.settings.maximumTabBarRows
        )

        VStack(spacing: 0) {
            HStack(spacing: WorkspaceTabLayout.spacing) {
                Text("SugarBarn")
                    .font(.callout.weight(.semibold))
                    .padding(.trailing, 8)
                    .frame(width: WorkspaceTabLayout.titleWidth, height: WorkspaceTabLayout.rowHeight, alignment: .trailing)
                    .overlay { windowDragRegion }
                tabRow(tabs[layout.rows.first ?? 0..<0], activeID: activeID)
                HStack(spacing: WorkspaceTabLayout.spacing) {
                    if layout.visible.count < tabs.count {
                        let hidden = Array(tabs[..<layout.visible.lowerBound]) + Array(tabs[layout.visible.upperBound...])
                        overflowMenu(hidden)
                        tabButton("上一个标签", icon: "arrowtriangle.left.fill", shortcut: "previousTab") { browser.cycleTab(-1) }
                        tabButton("下一个标签", icon: "arrowtriangle.right.fill", shortcut: "nextTab") { browser.cycleTab(1) }
                    }
                    tabButton("新建标签", icon: "plus", shortcut: "newTab") { browser.newTab() }
                }
            }
            .padding(.trailing, WorkspaceTabLayout.edgePadding)
            .overlay(alignment: .bottom) { underline(isLastRow: layout.rows.count <= 1) }

            ForEach(layout.rows.indices.dropFirst(), id: \.self) { index in
                tabRow(tabs[layout.rows[index]], activeID: activeID)
                    .padding(.horizontal, WorkspaceTabLayout.edgePadding)
                    .overlay(alignment: .bottom) { underline(isLastRow: index == layout.rows.count - 1) }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(style == .fluent ? AnyShapeStyle(theme.windowColor) : theme.chromeBackground)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    @ViewBuilder
    private func underline(isLastRow: Bool) -> some View {
        let mode = browser.settings.selectedTabBarUnderline
        if mode == .everyRow || (mode == .lastRow && isLastRow) {
            Rectangle()
                .fill(Color.primary.opacity(contrast == .increased ? 0.55 : 0.17))
                .frame(height: 1 / scale)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func labelWidth(_ tab: BrowserTab) -> CGFloat {
        // Measure with the selected font so switching tabs doesn't change the layout.
        let textWidth = (tab.label as NSString).size(withAttributes: [.font: TabDropTarget.selectedFont]).width
        return min(150, max(58, ceil(textWidth) + 24))
    }

    private func tabRow(_ tabs: ArraySlice<BrowserTab>, activeID: UUID) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: WorkspaceTabLayout.spacing) {
                ForEach(tabs) { tab in
                    tabItem(tab, selected: tab.id == activeID)
                }
            }
            windowDragRegion.frame(maxWidth: .infinity)
        }
        .frame(height: WorkspaceTabLayout.rowHeight)
    }

    private var windowDragRegion: some View {
        WindowDragRegion(onDoubleClick: browser.toggleWindowMaximized).accessibilityHidden(true)
    }

    private func overflowMenu(_ tabs: [BrowserTab]) -> some View {
        Menu {
            ForEach(tabs) { tab in
                Button(tab.label) {
                    guard browser.tabs.contains(where: { $0.id == tab.id }) else { return }
                    browser.activateTab(tab)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .fixedSize()
        .frame(width: WorkspaceTabLayout.controlWidth)
        .accessibilityLabel("更多标签")
        .help("更多标签（\(tabs.count)）")
    }

    private func tabButton(_ title: String, icon: String, shortcut: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .frame(width: WorkspaceTabLayout.controlWidth, height: 26)
                .contentShape(Rectangle())
                .accessibilityLabel(title)
        }
        .buttonStyle(AppButtonStyle.borderless)
        .help([title, browser.settings.shortcut(for: shortcut).label].filter { !$0.isEmpty }.joined(separator: " "))
    }

    private func tabItem(_ tab: BrowserTab, selected: Bool) -> some View {
        HStack(spacing: WorkspaceTabLayout.spacing) {
            TabDropTarget(browser: browser, tab: tab, sleeping: tab.isSleeping, selected: selected)
                .frame(width: labelWidth(tab), height: 20)
            Button("关闭 \(tab.label)", systemImage: "xmark") { browser.closeTab(tab) }
                .labelStyle(.iconOnly)
                .buttonStyle(TabCloseStyle(width: closeWidth))
                .help("关闭标签")
        }
        .padding(.vertical, 2).padding(.leading, tabLeading).padding(.trailing, tabTrailing)
        .modifier(TabAppearance(selected: selected))
        .modifier(KeyboardContextMenu { browser.configuredMenu(.tab, defaults: browser.tabCommands(tab)) })
    }

    private struct TabAppearance: ViewModifier {
        @Environment(\.workspaceStyle) private var style
        @Environment(\.appTheme) private var theme
        @State private var hovered = false
        let selected: Bool

        func body(content: Content) -> some View {
            let shape = RoundedRectangle(cornerRadius: 5)
            content
                .background {
                    if style == .fluent {
                        FluentModeBackground(selected: selected, hovered: hovered, markerWidth: 32)
                    } else {
                        shape.fill(selected ? theme.selectionColor(fallbackOpacity: 0.25) : theme.controlColor.opacity(0.6))
                    }
                }
                .overlay {
                    if style == .macOS && selected {
                        shape.strokeBorder(theme.accentColor).allowsHitTesting(false)
                    }
                }
                .onHover { if style == .fluent { hovered = $0 } }
        }
    }

    private struct TabCloseStyle: ButtonStyle {
        let width: CGFloat
        @Environment(\.appTheme) private var theme
        @State private var hovering = false

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(theme.palette == nil && !hovering ? .secondary : theme.buttonColor)
                .frame(width: width, height: 24)
                .background(theme.buttonColor.opacity(configuration.isPressed ? 0.15 : hovering ? 0.08 : 0),
                            in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

private struct WindowDragRegion: NSViewRepresentable {
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> DragView { DragView() }

    func updateNSView(_ nsView: DragView, context: Context) {
        nsView.onDoubleClick = onDoubleClick
    }

    final class DragView: NSView {
        var onDoubleClick: (() -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { onDoubleClick?() }
            else { window?.performDrag(with: event) }
        }
    }
}
