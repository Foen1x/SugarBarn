import FileCore
import Foundation

struct ResourceLibrary: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name = ""
    var members: [LocationReference] = []
    var defaultMemberID: String?

    var destination: LocationReference? { members.first { $0.id == defaultMemberID } }

    mutating func removeMember(_ id: String) {
        members.removeAll { $0.id == id }
        if defaultMemberID == id { defaultMemberID = nil }
    }

    func contents(showHidden: Bool) -> (rows: [FileEntry], missing: [String]) {
        var entries: [FileEntry] = []
        var missing: [String] = []
        var seen: Set<String> = []
        for member in members {
            guard let folder = member.availableURL else {
                missing.append(member.url.path + " · 卷离线")
                continue
            }
            do {
                let files = try DirectoryReader.entries(in: folder, showHidden: showHidden, includeDetailMetadata: false)
                entries += files.filter { seen.insert($0.id).inserted }
            } catch {
                missing.append(member.url.path + " · " + error.localizedDescription)
            }
        }
        return (entries, missing)
    }
}

extension Browser {
    func openResourceLibrary(_ library: ResourceLibrary, focusFiles: Bool = true) {
        pane.navigate(toLibrary: library.id)
        if focusFiles { focus(.files) }
        saveWorkspace()
    }

    func refreshResourceLibraries() {
        for tab in tabs {
            if tab.left.resourceLibraryID != nil { tab.left.refreshVolumes() }
            if tab.right?.resourceLibraryID != nil { tab.right?.refreshVolumes() }
        }
    }

    func editResourceLibrary(_ library: ResourceLibrary? = nil) {
        resourceLibraryDraft = ResourceLibraryEdit(draft: library ?? ResourceLibrary(), existing: library != nil)
    }

    func resourceLibraryMenu(_ collection: ResourceLibrary) -> MenuParts {
        MenuParts(primary: [
            FileCommand(title: "编辑资料库…", icon: "pencil", key: "editLibrary") {
                guard let current = self.library.resourceLibraries.first(where: { $0.id == collection.id }) else { return }
                self.editResourceLibrary(current)
            },
            FileCommand(title: "移除资料库", icon: "minus.circle", key: "removeLibrary") {
                self.library.resourceLibraries.removeAll { $0.id == collection.id }
            }
        ])
    }
}

struct ResourceLibraryEdit: Identifiable {
    let id = UUID()
    let draft: ResourceLibrary
    let existing: Bool
}

extension Library {
    func saveResourceLibrary(_ draft: ResourceLibrary, replacing original: ResourceLibrary?) throws {
        if let original {
            guard let index = resourceLibraries.firstIndex(where: { $0.id == original.id }) else {
                throw FileProblem("资料库已在另一窗口移除。")
            }
            guard resourceLibraries[index] == original else {
                throw FileProblem("资料库已在另一窗口更新，请重新打开编辑。")
            }
            resourceLibraries[index] = draft
        } else {
            resourceLibraries.append(draft)
        }
    }
}
