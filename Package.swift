// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SugarBarn",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "SugarBarn", targets: ["SugarBarn"]),
        .executable(name: "SugarBarnAskPass", targets: ["SugarBarnAskPass"])
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.18.0"),
        .package(url: "https://github.com/LebJe/TOMLKit.git", exact: "0.6.0")
    ],
    targets: [
        .systemLibrary(name: "CLibArchive"),
        .target(name: "FinderFavoritesBridge"),
        .target(name: "FileCore", dependencies: ["CLibArchive"]),
        .executableTarget(
            name: "SugarBarn",
            dependencies: ["FileCore", "FinderFavoritesBridge", .product(name: "SwiftTerm", package: "SwiftTerm"), "TOMLKit"],
            resources: [.copy("Resources/AppIcons"), .copy("Resources/FileIconThemes")]
        ),
        .executableTarget(name: "SugarBarnAskPass", dependencies: ["FileCore"]),
        .testTarget(name: "FileCoreTests", dependencies: ["FileCore"]),
        .testTarget(name: "SugarBarnTests", dependencies: ["SugarBarn"])
    ]
)
