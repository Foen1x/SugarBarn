import Foundation

enum WorkspaceModule: String, CaseIterable, Codable, Identifiable {
    case preview = "预览"
    case inspector = "信息"
    case terminal = "终端"

    var id: Self { self }
    var icon: String {
        switch self {
        case .preview: "eye"
        case .inspector: "info.circle"
        case .terminal: "terminal"
        }
    }
}

enum ModulePlacement: String, CaseIterable, Identifiable {
    case none = "隐藏"
    case right = "右侧"
    case bottom = "底部"
    var id: Self { self }
}

struct WorkspaceModuleLayout: Codable, Equatable {
    private(set) var right: [WorkspaceModule] = []
    private(set) var bottom: [WorkspaceModule] = []

    static let productDefault = Self()

    func placement(of module: WorkspaceModule) -> ModulePlacement {
        if right.contains(module) { return .right }
        if bottom.contains(module) { return .bottom }
        return .none
    }

    mutating func setPlacement(_ placement: ModulePlacement, for module: WorkspaceModule) {
        guard placement != self.placement(of: module) else { return }
        right.removeAll { $0 == module }
        bottom.removeAll { $0 == module }
        switch placement {
        case .right: right.append(module)
        case .bottom: bottom.append(module)
        case .none: break
        }
    }

    func modules(in placement: ModulePlacement) -> [WorkspaceModule] {
        switch placement {
        case .none: []
        case .right: right
        case .bottom: bottom
        }
    }

    func canMove(_ module: WorkspaceModule, by offset: Int) -> Bool {
        let modules = modules(in: placement(of: module))
        guard let index = modules.firstIndex(of: module) else { return false }
        return modules.indices.contains(index + offset)
    }

    mutating func move(_ module: WorkspaceModule, by offset: Int) {
        let placement = placement(of: module)
        let modules = modules(in: placement)
        guard let index = modules.firstIndex(of: module), modules.indices.contains(index + offset) else { return }
        switch placement {
        case .right: right.swapAt(index, index + offset)
        case .bottom: bottom.swapAt(index, index + offset)
        case .none: break
        }
    }

    func normalized() -> Self {
        var seen: Set<WorkspaceModule> = []
        let right = right.filter { seen.insert($0).inserted }
        let bottom = bottom.filter { seen.insert($0).inserted }
        return Self(right: right, bottom: bottom)
    }
}

extension Browser {
    var moduleInspectorVisible: Bool { showingInspector || isWorkspaceModuleVisible(.inspector) }
    var moduleTerminalVisible: Bool { bottom == .terminal || isWorkspaceModuleVisible(.terminal) }

    func visibleWorkspaceModules(in placement: ModulePlacement) -> [WorkspaceModule] {
        workspaceModules.modules(in: placement).filter { !hiddenWorkspaceModules.contains($0) }
    }

    func isWorkspaceModuleVisible(_ module: WorkspaceModule) -> Bool {
        workspaceModules.placement(of: module) != .none && !hiddenWorkspaceModules.contains(module)
    }

    func configureWorkspaceModules(_ proposed: WorkspaceModuleLayout, clearTransient: Bool = false) {
        installWorkspaceModules(proposed, clearTransient: clearTransient)
        let moduleLayout = workspaceModules == .productDefault ? nil : workspaceModules
        if let id = workspaceID, let index = library.namedWorkspaces.firstIndex(where: { $0.id == id }) {
            library.namedWorkspaces[index].snapshot.moduleLayout = moduleLayout
        }
        saveWorkspace()
    }

    func installWorkspaceModules(_ layout: WorkspaceModuleLayout, clearTransient: Bool = false) {
        workspaceModules = layout.normalized()
        hiddenWorkspaceModules.removeAll()
        if clearTransient || workspaceModules.placement(of: .inspector) != .none { showingInspector = false }
        if bottom == .terminal, clearTransient || workspaceModules.placement(of: .terminal) != .none { bottom = nil }
    }

    func hideWorkspaceModule(_ module: WorkspaceModule) {
        hiddenWorkspaceModules.insert(module)
        focusOrReport(.files)
    }
}
