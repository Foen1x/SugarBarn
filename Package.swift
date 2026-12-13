// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Macosplorer",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Macosplorer", targets: ["Macosplorer"]),
        .executable(name: "MacosplorerAskPass", targets: ["MacosplorerAskPass"])
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.18.0")
    ],
    targets: [
        .systemLibrary(name: "CLibArchive"),
        .target(name: "FileCore", dependencies: ["CLibArchive"]),
        .executableTarget(
            name: "Macosplorer",
            dependencies: ["FileCore", .product(name: "SwiftTerm", package: "SwiftTerm")],
            resources: [.copy("Resources/AppIcons"), .copy("Resources/FileIconThemes")]
        ),
        .executableTarget(name: "MacosplorerAskPass", dependencies: ["FileCore"]),
        .testTarget(name: "FileCoreTests", dependencies: ["FileCore"]),
        .testTarget(name: "MacosplorerTests", dependencies: ["Macosplorer"])
    ]
)
