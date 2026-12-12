import FileCore
import SwiftUI

struct SelectionCriteria {
    var prefix = ""
    var contains = ""
    var suffix = ""
    var fileExtension = ""

    private static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]

    private var normalizedExtension: String { fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }
    var isEmpty: Bool { prefix.isEmpty && contains.isEmpty && suffix.isEmpty && normalizedExtension.isEmpty }

    func matches(_ entry: FileEntry) -> Bool {
        let options = Self.options
        let ext = normalizedExtension
        return (prefix.isEmpty || entry.name.range(of: prefix, options: options.union(.anchored)) != nil)
            && (contains.isEmpty || entry.name.range(of: contains, options: options) != nil)
            && (suffix.isEmpty || entry.name.range(of: suffix, options: options.union([.anchored, .backwards])) != nil)
            && (ext.isEmpty || (!entry.browsable && entry.url.pathExtension.compare(ext, options: options) == .orderedSame))
    }
}

struct ConditionalSelectionSheet: View {
    let browser: Browser
    let pane: Pane
    @Environment(\.dismiss) private var dismiss
    @State private var criteria = SelectionCriteria()
    @State private var append = false
    @State private var includeFilteredOut = true

    var body: some View {
        let candidates = pane.conditionCandidates(includeFilteredOut: includeFilteredOut)
        let matches = criteria.isEmpty ? [] : candidates.filter(criteria.matches)
        VStack(alignment: .leading, spacing: 13) {
            Text("按条件选择").font(.title2)
            Text(pane.directory?.path ?? "").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Form {
                TextField("名称前缀", text: $criteria.prefix)
                TextField("名称包含", text: $criteria.contains)
                TextField("名称后缀", text: $criteria.suffix)
                TextField("扩展名", text: $criteria.fileExtension)
                if pane.hasSearch {
                    Picker("范围", selection: $includeFilteredOut) {
                        Text("当前目录，执行时清除筛选").tag(true)
                        Text("当前可见项目").tag(false)
                    }
                }
                Picker("选择方式", selection: $append) {
                    Text("替换现有选择").tag(false)
                    Text("追加到现有选择").tag(true)
                }
            }.formStyle(.columns)
            Text("匹配 \(matches.count) 项，检查 \(candidates.count) 项")
                .monospacedDigit().accessibilityAddTraits(.updatesFrequently)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("选中匹配项目") {
                    pane.selectMatching(Set(matches.map(\.id)), append: append, includeFilteredOut: includeFilteredOut)
                    dismiss()
                    browser.focusOrReport(.files)
                }
                .keyboardShortcut(.defaultAction).disabled(matches.isEmpty)
            }
        }
        .padding(19).frame(width: 500)
    }
}

extension Browser {
    func selectByConditionCommand() -> FileCommand {
        let pane = pane
        let reason = pane.showsSource || pane.directory == nil ? "请打开实际目录" : nil
        return FileCommand(title: "按条件选择…", icon: "checklist", reason: reason) {
            self.showingConditionalSelection = true
        }
    }
}
