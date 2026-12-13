import AppKit

enum AppIcon: String, CaseIterable, Codable, Identifiable {
    case dualPane = "A-dual-pane"
    case directory = "B-directory"
    case dropStack = "C-drop-stack"
    case terminal = "D-terminal"
    case remoteTransfer = "E-remote-transfer"

    var id: Self { self }

    var title: String {
        switch self {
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
    static let appResources = Bundle.main.url(forResource: "Macosplorer_Macosplorer", withExtension: "bundle")
        .flatMap { Bundle(url: $0) } ?? .module
}
