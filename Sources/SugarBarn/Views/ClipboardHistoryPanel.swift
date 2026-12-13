import SwiftUI

struct ClipboardHistoryPanel: View {
    let windowSize: CGSize
    var closePanel: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appTheme) private var theme
    @State private var query = ""
    @State private var entries: [ClipboardHistoryEntry] = []
    @State private var expandedID: String?
    @State private var fullText: String?
    @State private var confirmingClear = false
    @State private var readError: String?
    @FocusState private var searchFocused: Bool

    private let history = ClipboardHistory.shared

    private struct SearchRequest: Equatable {
        let query: String
        let revision: Int
    }

    private var subdued: Color {
        theme.palette.map { Color(nsColor: $0.secondaryText) } ?? .secondary
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("剪贴板历史").font(.headline)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(subdued)
                    TextField("搜索剪贴板历史", text: $query)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("搜索剪贴板历史")
                        .focused($searchFocused)
                }
                .padding(7)
                .background(theme.surfaceColor, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(theme.borderColor).allowsHitTesting(false) }
                Button {
                    confirmingClear = true
                } label: {
                    Label("清空历史", systemImage: "trash").padding(.horizontal, 7).frame(height: 26)
                }
                    .disabled(entries.isEmpty && query.isEmpty)
                iconButton("关闭", systemImage: "xmark") {
                    if let closePanel { closePanel() } else { dismiss() }
                }
                    .keyboardShortcut(.cancelAction)
            }
            .buttonStyle(ClipboardHoverStyle())
            .padding(14)
            .background(theme.controlColor)
            Rectangle().fill(theme.borderColor).frame(height: 1)
            if entries.isEmpty {
                ContentUnavailableView(query.isEmpty ? "剪贴板历史为空" : "没有匹配的记录",
                                       systemImage: query.isEmpty ? "clipboard" : "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in
                            row(entry)
                            Rectangle().fill(theme.borderColor).frame(height: 1)
                        }
                    }
                }
            }
            if let issue = readError ?? history.issue {
                Text(issue)
                    .font(.caption)
                    .foregroundStyle(theme.detailColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(theme.controlColor)
            }
        }
        .frame(width: windowSize.width * 0.8, height: windowSize.height * 0.8)
        .background(theme.surfaceColor)
        .onAppear { searchFocused = true }
        .task(id: SearchRequest(query: query, revision: history.revision)) {
            do {
                let matches = try await history.entries(matching: query)
                try Task.checkCancellation()
                entries = matches
                readError = nil
                if let expandedID, !matches.contains(where: { $0.id == expandedID }) { self.expandedID = nil }
            } catch is CancellationError {
                return
            } catch { readError = error.localizedDescription }
        }
        .task(id: expandedID) {
            fullText = nil
            guard let expandedID else { return }
            do {
                let contents = try await history.text(id: expandedID)
                try Task.checkCancellation()
                fullText = contents
            } catch is CancellationError {
                return
            } catch { readError = error.localizedDescription }
        }
        .confirmationDialog("清空所有剪贴板历史？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清空历史", role: .destructive) { history.clear() }
        }
    }

    private func row(_ entry: ClipboardHistoryEntry) -> some View {
        let expanded = expandedID == entry.id
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Button {
                    fullText = nil
                    expandedID = expanded ? nil : entry.id
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").frame(width: 12).foregroundStyle(subdued)
                        Image(systemName: entry.kind.icon).frame(width: 18).foregroundStyle(theme.accentColor)
                        Text(entry.preview.isEmpty ? entry.kind.title : entry.preview)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 5).padding(.horizontal, 4)
                }
                .accessibilityHint(expanded ? "收起记录" : "展开记录")

                Text(entry.date, format: .dateTime.month().day().hour().minute())
                    .foregroundStyle(subdued)
                    .font(.caption)
                    .padding(.top, 4)
                iconButton("删除记录", systemImage: "trash") { history.remove(id: entry.id) }
                iconButton("再次复制", systemImage: "doc.on.doc") { Task { await history.copy(id: entry.id) } }
            }
            .buttonStyle(ClipboardHoverStyle())
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(expanded ? theme.selectionColor(fallbackOpacity: 0.10) : .clear)
            if expanded, let fullText {
                Text(fullText.isEmpty ? entry.kind.title : fullText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 60)
                    .padding(.trailing, 14)
                    .padding(.vertical, 10)
                    .background(theme.windowColor)
            }
        }
    }

    private func iconButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage).frame(width: 26, height: 26)
        }
        .accessibilityLabel(title)
        .help(title)
    }
}

private struct ClipboardHoverStyle: ButtonStyle {
    @Environment(\.appTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let raised = hovering && enabled && !configuration.isPressed
        let highlighted = raised || (enabled && configuration.isPressed)
        return configuration.label
            .foregroundStyle(theme.buttonColor)
            .opacity(enabled ? 1 : 0.45)
            .background {
                if highlighted {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(theme.selectionColor(fallbackOpacity: configuration.isPressed ? 0.22 : 0.12))
                        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(theme.borderColor) }
                }
            }
            .offset(y: raised && !reduceMotion ? -1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: raised)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
