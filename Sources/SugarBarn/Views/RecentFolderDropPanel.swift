import AppKit
import FileCore
import SwiftUI

final class RecentFolderDropArea {
    weak var view: NSView?
    init(_ view: NSView) { self.view = view }
}

struct RecentFolderDropPanel: View {
    @Environment(\.workspaceStyle) private var workspaceStyle
    @Environment(\.displayScale) private var scale
    @Environment(\.appTheme) private var theme
    let browser: Browser

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label("最近访问的文件夹", systemImage: "clock")
                .font(.headline)
                .padding(10)
            Divider()
            if browser.library.recentFolders.isEmpty {
                Text("暂无最近访问的文件夹")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(10)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(browser.library.recentFolders) { folder in
                            Row(browser: browser, folder: folder)
                        }
                    }
                    .padding(6)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if workspaceStyle == .fluent {
                RoundedRectangle(cornerRadius: 8)
                    .fill(theme.surfaceColor)
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 5)
            } else {
                theme.surfaceColor
            }
        }
        .overlay(alignment: .leading) {
            if workspaceStyle == .fluent {
                RoundedRectangle(cornerRadius: 8).strokeBorder(theme.borderColor, lineWidth: 1 / scale)
                    .allowsHitTesting(false)
            } else {
                Rectangle().fill(theme.borderColor).frame(width: 1).allowsHitTesting(false)
            }
        }
        .padding([.top, .trailing], workspaceStyle == .fluent ? 8 : 0)
    }

    private struct Row: View {
        @Environment(\.appTheme) private var theme
        let browser: Browser
        let folder: LocationReference
        @State private var hovering = false

        var body: some View {
            HStack(spacing: 8) {
                Image(systemName: "folder").foregroundStyle(theme.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(folder.name).lineLimit(1)
                    Text(folder.url.deletingLastPathComponent().path)
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(7)
            .background(hovering ? theme.selectionColor() : .clear, in: RoundedRectangle(cornerRadius: 5))
            .background(DropRegion(browser: browser, id: folder.id))
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityLabel("拖入 \(folder.name)")
            .help(folder.url.path)
            .onDrop(of: [FileDragSelection.stackType], isTargeted: $hovering) { _ in
                browser.acceptRecentFolderDrop(folder)
            }
        }
    }

    private struct DropRegion: NSViewRepresentable {
        let browser: Browser
        let id: String

        func makeNSView(context: Context) -> NSView { NSView() }

        func updateNSView(_ view: NSView, context: Context) {
            browser.recentFolderDropViews[id] = RecentFolderDropArea(view)
        }
    }
}
