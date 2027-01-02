import SwiftUI
import FileCore

/// One instance per sheet. A missing dictionary entry inherits. An explicit
/// empty menu overrides the global menu with this scene's product defaults.
@MainActor
@Observable
final class LayoutDraft {
    struct Target: Hashable {
        let workspace: Bool
        let object: MenuObject?
        var global: Self { Self(workspace: false, object: object) }
        var name: String { (workspace ? "本工作区" : "全局") + " · " + (object?.rawValue ?? "工具栏") }
    }

    enum Value: Equatable {
        case menu([MenuPlacement])
        case toolbar(ToolbarLayout)
    }

    let workspaceID: UUID?
    let workspaceName: String?
    private var original: [Target: Value] = [:]
    private var values: [Target: Value] = [:]
    private var visited: Set<Target> = []
    // Keep the base of a gesture even when another scope changes later.
    private var editingBase: [Target: Value] = [:]
    private var beforeEditing: [Target: Value] = [:]
    private var inheritedEdits: Set<Target> = []

    init(workspaceID: UUID?) {
        self.workspaceID = workspaceID
        workspaceName = Library.shared.namedWorkspaces.first { $0.id == workspaceID }?.name
    }

    private func raw(_ target: Target) -> Value? {
        let library = Library.shared
        let workspace = library.namedWorkspaces.first { $0.id == workspaceID }
        if let object = target.object {
            return (target.workspace ? workspace?.menuOverrides?[object] : library.menuLayouts[object]).map(Value.menu)
        }
        return (target.workspace ? workspace?.toolbarOverride : library.toolbarLayout).map(Value.toolbar)
    }

    func visit(_ target: Target) {
        if target.workspace { visit(target.global) }
        guard visited.insert(target).inserted else { return }
        reload(target)
    }

    func reload(_ target: Target) {
        original[target] = raw(target)
        values[target] = original[target]
        endEdit(target)
    }

    private func endEdit(_ target: Target) {
        editingBase[target] = nil
        beforeEditing[target] = nil
        inheritedEdits.remove(target)
    }

    private func resolved(_ target: Target) -> Value? {
        if let value = values[target] { return value }
        return target.workspace ? values[target.global] : nil
    }

    func source(_ target: Target) -> String {
        if let value = values[target] {
            if case .menu(let items) = value, items.isEmpty { return "产品默认（独立）" }
            return target.workspace ? "本工作区" : "全局"
        }
        return target.workspace && values[target.global] != nil ? "全局" : "产品默认"
    }

    func menu(_ target: Target) -> [MenuPlacement]? {
        if case .menu(let placements) = resolved(target) { return placements }
        return nil
    }

    func toolbar(_ target: Target) -> ToolbarLayout {
        if case .toolbar(let layout) = resolved(target) { return layout }
        return .productDefault
    }

    func followGlobal(_ target: Target) {
        guard target.workspace else { return }
        endEdit(target)
        values[target] = nil
    }

    func reset(_ target: Target) {
        endEdit(target)
        values[target] = target.workspace ? (target.object == nil ? .toolbar(.productDefault) : .menu([])) : nil
    }

    func edit(_ target: Target, from base: Value, to value: Value) {
        if editingBase[target] == nil {
            beforeEditing[target] = values[target]
            editingBase[target] = base
            if target.workspace && values[target] == nil { inheritedEdits.insert(target) }
        }
        if equivalent(value, editingBase[target]) {
            values[target] = beforeEditing[target]
            endEdit(target)
        } else {
            values[target] = value
        }
    }

    private func equivalent(_ lhs: Value?, _ rhs: Value?) -> Bool {
        if case .menu(let a) = lhs, case .menu(let b) = rhs {
            return MenuSection.allCases.allSatisfy { section in
                a.filter { $0.section == section } == b.filter { $0.section == section }
            }
        }
        if case .toolbar(let a) = lhs, case .toolbar(let b) = rhs {
            return a.style == b.style && a.items.elementsEqual(b.items) { $0.kind == $1.kind && $0.key == $1.key }
        }
        return lhs == rhs
    }

    var changes: [Target] {
        visited.filter { !equivalent(original[$0], values[$0]) }.sorted { $0.name < $1.name }
    }

    var conflicts: [Target] {
        let pending = Set(changes)
        let targets = pending.union(inheritedEdits.intersection(pending).map(\.global))
        return targets.filter { original[$0] != raw($0) }.sorted { $0.name < $1.name }
    }

    private func validate(_ target: Target) throws {
        switch values[target] {
        case .menu(let placements):
            guard let object = target.object else { throw FileProblem("无效的菜单对象") }
            var known = Set(object.editableKeys)
            if case .menu(let base) = editingBase[target] { known.formUnion(base.map(\.id)) }
            var seen = Set<String>()
            for entry in placements {
                guard known.contains(entry.id), seen.insert(entry.id).inserted,
                      object.fixedSection(for: entry.id).map({ $0 == entry.section }) != false else {
                    throw FileProblem("请检查「\(target.name)」中的 \(entry.id)。")
                }
            }
        case .toolbar(let layout):
            var existing: [ToolbarItem] = []
            if case .toolbar(let base) = editingBase[target] { existing = base.items }
            var ids = Set<UUID>()
            for item in layout.items {
                guard target.object == nil, ids.insert(item.id).inserted,
                      item.kind != .command || item.key.map(ToolbarLayout.catalog.contains) == true || existing.contains(item) else {
                    throw FileProblem("工具栏项目无效，请检查当前顺序。")
                }
            }
        case nil: break
        }
    }

    // All checks precede the first assignment. UserDefaults persists the
    // individual keys separately. Never write a stale whole-workspace snapshot.
    func commit() throws {
        let library = Library.shared
        var workspaces = library.namedWorkspaces
        var menus = library.menuLayouts
        let index = workspaces.firstIndex { $0.id == workspaceID }
        let pending = changes
        if pending.contains(where: \.workspace), index == nil { throw FileProblem("原工作区已删除，无法保存。") }
        guard conflicts.isEmpty else { throw FileProblem("配置已变化，请先处理冲突。") }
        for target in pending { try validate(target) }
        for target in pending {
            if let object = target.object {
                let layout: [MenuPlacement]?
                if case .menu(let placements) = values[target] { layout = placements } else { layout = nil }
                if target.workspace, let index {
                    var overrides = workspaces[index].menuOverrides ?? [:]
                    overrides[object] = layout
                    workspaces[index].menuOverrides = overrides.isEmpty ? nil : overrides
                } else {
                    menus[object] = layout
                }
            } else {
                let layout: ToolbarLayout?
                if case .toolbar(let draft) = values[target] { layout = draft } else { layout = nil }
                if target.workspace, let index { workspaces[index].toolbarOverride = layout }
                else { library.toolbarLayout = layout }
            }
        }
        if menus != library.menuLayouts { library.menuLayouts = menus }
        if pending.contains(where: \.workspace) { library.namedWorkspaces = workspaces }
        for target in pending { reload(target) }
    }

    func discard() {
        for target in visited { reload(target) }
    }

    func saveInteractively() -> Bool {
        while let target = conflicts.first {
            let observed = raw(target)
            let prompt = NSAlert()
            prompt.messageText = "「\(target.name)」已在其他位置更改"
            prompt.informativeText = "有变化的配置：" + conflicts.map(\.name).joined(separator: "、")
            let dependent = inheritedEdits.intersection(changes).filter { $0.global == target }
            if !dependent.isEmpty {
                prompt.informativeText += "\n重载将同时放弃基于原布局的工作区草稿。"
            }
            prompt.addButton(withTitle: "继续编辑")
            prompt.addButton(withTitle: "重载该项")
            prompt.addButton(withTitle: changes.contains(target) ? "覆盖该项" : "保留工作区副本")
            switch prompt.runModal() {
            case .alertSecondButtonReturn:
                reload(target)
                for item in dependent { reload(item) }
                return false
            case .alertThirdButtonReturn:
                let hasDraft = changes.contains(target)
                original[target] = observed
                if !hasDraft { values[target] = observed }
            default: return false
            }
        }
        do { try commit(); return true }
        catch { showError("无法保存布局", error.localizedDescription); return false }
    }
}
