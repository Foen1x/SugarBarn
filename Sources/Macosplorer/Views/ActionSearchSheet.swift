import SwiftUI

struct ActionSearchSheet: View {
    let browser: Browser
    @Environment(\.openWindow) private var openWindow
    @State private var query = ""
    @State private var selection: String?
    @FocusState private var editing: Bool

    var body: some View {
        let results = browser.searchableActions(openWindow: openWindow).filter { $0.matches(query) }
        VStack(alignment: .leading, spacing: 12) {
            Text("查找操作").font(.title2)
            TextField("搜索菜单和操作", text: $query)
                .focused($editing)
                .onSubmit { run(results) }
                .onKeyPress(.downArrow) { move(1, in: results); return .handled }
                .onKeyPress(.upArrow) { move(-1, in: results); return .handled }
            ScrollViewReader { proxy in
                List(selection: $selection) {
                    ForEach(results) { action in
                        row(action).id(action.id).tag(action.id).onTapGesture(count: 2) {
                            if action.command.enabled { browser.runSearchedAction(action.id) }
                        }
                    }
                }
                .onChange(of: selection) { _, id in if let id { proxy.scrollTo(id) } }
            }
            .overlay {
                if results.isEmpty { ContentUnavailableView.search(text: query).allowsHitTesting(false) }
            }
            HStack {
                Spacer()
                Button("关闭") { browser.showingActionSearch = false }.keyboardShortcut(.cancelAction)
                Button("执行") { run(results) }.keyboardShortcut(.defaultAction)
                    .disabled(!results.contains { $0.id == selection && $0.command.enabled })
            }
        }
        .padding(18)
        .frame(width: 605, height: 440)
        .onAppear { editing = true; selection = results.first?.id }
        .onChange(of: query) { _, _ in
            selection = results.first(where: { $0.command.enabled })?.id ?? results.first?.id
        }
    }

    private func row(_ action: SearchableAction) -> some View {
        HStack {
            Image(systemName: action.command.icon).frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(action.command.title)
                Text(action.menu + " → " + action.command.title).font(.caption).foregroundStyle(.secondary)
                if !action.object.isEmpty {
                    Text(action.object).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .help(action.object)
                }
                if let reason = action.command.reason { Text(reason).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if !action.command.hint.isEmpty { Text(action.command.hint).font(.caption.monospaced()) }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private func run(_ results: [SearchableAction]) {
        if let action = results.first(where: { $0.id == selection }), action.command.enabled { browser.runSearchedAction(action.id) }
    }

    private func move(_ delta: Int, in results: [SearchableAction]) {
        guard !results.isEmpty else { return }
        let index = results.firstIndex { $0.id == selection } ?? (delta > 0 ? -1 : results.count)
        selection = results[min(max(index + delta, 0), results.count - 1)].id
    }
}
