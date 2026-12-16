import FileCore
import SwiftUI

struct AdvancedSearchRequest: Identifiable {
    let id = UUID()
    let pane: Pane
    let root: LocationReference
    let criteria: AdvancedSearch
    let saved: SmartFolder?
}

extension Browser {
    func editAdvancedSearch(_ saved: SmartFolder? = nil, in target: Pane? = nil) {
        let pane = target ?? self.pane
        guard pane.resourceLibraryID == nil || saved != nil else { return }
        guard let root = saved?.root ?? pane.location else { return }
        var criteria = saved?.criteria ?? pane.advancedSearch ?? AdvancedSearch()
        if saved == nil && pane.advancedSearch == nil { criteria.name = pane.filter }
        let current = library.smartFolders.first { $0.id == pane.smartFolderID && $0.root == root }
        advancedSearchRequest = AdvancedSearchRequest(pane: pane, root: root, criteria: criteria, saved: saved ?? current)
    }

    func openSmartFolder(_ folder: SmartFolder, in pane: Pane? = nil) {
        runAdvancedSearch(folder.criteria, at: folder.root, in: pane ?? self.pane, savedID: folder.id)
    }

    func runAdvancedSearch(_ criteria: AdvancedSearch, at root: LocationReference, in target: Pane, savedID: UUID?) {
        if target.resourceLibraryID != nil || target.location != root { navigate(root, in: target, focusFiles: false) }
        target.applyAdvancedSearch(criteria, savedID: savedID)
        if target === self.pane { focus(.files) }
    }
}

struct AdvancedSearchSheet: View {
    let browser: Browser
    let request: AdvancedSearchRequest
    @Environment(\.appTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var criteria: AdvancedSearch
    @State private var resultSetName: String
    @State private var minimum: String
    @State private var maximum: String
    @State private var since: Date
    @State private var until: Date
    @State private var useSince: Bool
    @State private var useUntil: Bool

    init(browser: Browser, request: AdvancedSearchRequest) {
        self.browser = browser
        self.request = request
        let criteria = request.criteria
        _criteria = State(initialValue: criteria)
        _resultSetName = State(initialValue: request.saved?.name ?? "")
        _minimum = State(initialValue: criteria.minimumSize.map(String.init) ?? "")
        _maximum = State(initialValue: criteria.maximumSize.map(String.init) ?? "")
        _since = State(initialValue: criteria.modifiedFrom ?? .now)
        let end = criteria.modifiedBefore.flatMap { Calendar.current.date(byAdding: .day, value: -1, to: $0) }
        _until = State(initialValue: end ?? .now)
        _useSince = State(initialValue: criteria.modifiedFrom != nil)
        _useUntil = State(initialValue: criteria.modifiedBefore != nil)
    }

    private var validated: AdvancedSearch? {
        var result = criteria
        result.minimumSize = Int64(minimum)
        result.maximumSize = Int64(maximum)
        guard (minimum.isEmpty || (result.minimumSize ?? -1) >= 0),
              (maximum.isEmpty || (result.maximumSize ?? -1) >= 0),
              (result.minimumSize ?? 0) <= (result.maximumSize ?? .max) else { return nil }
        let calendar = Calendar.current
        result.modifiedFrom = useSince ? calendar.startOfDay(for: since) : nil
        result.modifiedBefore = useUntil ? calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: until)) : nil
        guard (result.modifiedFrom ?? .distantPast) < (result.modifiedBefore ?? .distantFuture) else { return nil }
        return result
    }

    private var savedName: String { resultSetName.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("高级搜索").font(.title2)
            Text(request.root.url.path).font(.callout).textSelection(.enabled)
            Text(AdvancedSearch.scopeDescription).font(.caption).foregroundStyle(.secondary)
            Form {
                TextField("名称包含", text: $criteria.name)
                TextField("内容包含", text: $criteria.content, prompt: Text("输入正文关键词（可选）"))
                Text(AdvancedSearch.contentDescription).font(.caption).foregroundStyle(.secondary)
                Picker("类型", selection: $criteria.kind) {
                    ForEach(AdvancedSearch.Kind.allCases) { Text($0.rawValue).tag($0) }
                }
                LabeledContent("大小（字节）") {
                    TextField("最小", text: $minimum).accessibilityLabel("最小字节数")
                    Text("至")
                    TextField("最大", text: $maximum).accessibilityLabel("最大字节数")
                }
                LabeledContent("修改时间") {
                    Toggle("起始日", isOn: $useSince)
                    DatePicker("起始日", selection: $since, displayedComponents: .date).labelsHidden().disabled(!useSince)
                    Toggle("结束日", isOn: $useUntil)
                    DatePicker("结束日", selection: $until, displayedComponents: .date).labelsHidden().disabled(!useUntil)
                }
                TextField("Finder 标签", text: $criteria.tag)
                PreferencesSeparator()
                TextField("搜索结果集名称", text: $resultSetName, prompt: Text("填写名称后可保存到侧栏"))
            }
            .formStyle(.columns)
            .scrollContentBackground(theme == .standard ? .automatic : .hidden)
            if validated == nil {
                Text("输入有效的大小和日期范围。").foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.saved == nil ? "保存搜索结果集" : "更新搜索结果集") { search(save: true) }
                    .disabled(validated == nil || savedName.isEmpty)
                Button("仅搜索") { search(save: false) }.keyboardShortcut(.defaultAction)
                    .disabled(validated == nil)
            }
        }
        .padding(20)
        .frame(width: 630)
        .background(theme.windowColor)
    }

    private func search(save: Bool) {
        guard let validated else { return }
        if save {
            let folder = SmartFolder(id: request.saved?.id ?? UUID(), name: savedName, root: request.root, criteria: validated)
            do {
                try browser.library.saveSmartFolder(folder, replacing: request.saved)
            } catch {
                showError("无法保存搜索结果集", error.localizedDescription)
                return
            }
            browser.openSmartFolder(folder, in: request.pane)
        } else {
            browser.runAdvancedSearch(validated, at: request.root, in: request.pane, savedID: nil)
        }
        dismiss()
    }
}
