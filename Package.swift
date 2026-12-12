// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Macosplorer",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Macosplorer", targets: ["Macosplorer"])],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.18.0")
    ],
    targets: [
        .target(name: "FileCore"),
        .executableTarget(
            name: "Macosplorer",
            dependencies: ["FileCore", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
        .testTarget(name: "FileCoreTests", dependencies: ["FileCore"])
    ]
)
