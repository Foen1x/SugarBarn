import FileCore
import SwiftUI

struct ResourceLibrarySheet: View {
    let browser: Browser
    @State private var draft: ResourceLibrary
    private let original: ResourceLibrary?
    @State private var selection: String?
    @Environment(\.dismiss) private var dismiss

    private var name: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(browser: Browser, edit: ResourceLibraryEdit) {
        self.browser = browser
        _draft = State(initialValue: edit.draft)
        original = edit.existing ? edit.draft : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("项目资料库").font(.title2)
            TextField("资料库名称", text: $draft.name)
            List(selection: $selection) {
                ForEach(draft.members) { member in
                    VStack(alignment: .leading) {
                        Text(member.id == draft.defaultMemberID ? "\(member.name) · 默认存入" : member.name)
                        Text(member.url.path).font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(member.id)
                }
            }
            HStack {
                Button("添加目录…") {
                    if let url = browser.selectFolder(message: "选择资料库成员目录"), !draft.members.contains(where: { $0.id == url.path }) {
                        let member = LocationReference(url)
                        draft.members.append(member)
                        selection = member.id
                    }
                }
                Button("移除成员") {
                    if let selection { draft.removeMember(selection) }
                    selection = nil
                }.disabled(selection == nil)
                Spacer()
                Picker("默认存入目录", selection: $draft.defaultMemberID) {
                    Text("未设置").tag(nil as String?)
                    ForEach(draft.members) { member in
                        let duplicate = draft.members.contains { $0.id != member.id && $0.name == member.name }
                        Text(duplicate ? member.url.path : member.name).tag(Optional(member.id))
                    }
                }
                .frame(maxWidth: 320)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }.keyboardShortcut(.defaultAction).disabled(name.isEmpty)
            }
        }
        .padding(18).frame(width: 580, height: 350)
    }

    private func save() {
        draft.name = name
        do {
            try browser.library.saveResourceLibrary(draft, replacing: original)
        } catch {
            showError("无法保存资料库", error.localizedDescription)
            return
        }
        dismiss()
    }
}
