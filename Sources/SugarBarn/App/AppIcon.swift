import AppKit

enum AppIcon: String, CaseIterable, Codable, Identifiable {
    case sugarBarn = "01-sugar-barn"
    case sugarCube = "02-sugar-cube"
    case fileTrays = "03-file-trays"
    case doubleDoors = "04-double-doors"
    case directoryTree = "05-directory-tree"
    case dualPane = "A-dual-pane"
    case directory = "B-directory"
    case dropStack = "C-drop-stack"
    case terminal = "D-terminal"
    case remoteTransfer = "E-remote-transfer"

    var id: Self { self }

    var title: String {
        switch self {
        case .sugarBarn: "糖仓"
        case .sugarCube: "方糖文件"
        case .fileTrays: "文件收纳"
        case .doubleDoors: "双开仓门"
        case .directoryTree: "目录枝"
        case .dualPane: "双窗格"
        case .directory: "目录探索"
        case .dropStack: "文件暂存"
        case .terminal: "目录终端"
        case .remoteTransfer: "远程互传"
        }
    }

    var image: NSImage? {
        guard let url = Bundle.appResources.url(forResource: rawValue, withExtension: "png", subdirectory: "AppIcons") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }

    @MainActor
    func apply() {
        if let image { NSApplication.shared.applicationIconImage = image }
    }
}

extension Bundle {
    static let appResources = Bundle.main.url(forResource: "SugarBarn_SugarBarn", withExtension: "bundle")
        .flatMap { Bundle(url: $0) } ?? .module
}
