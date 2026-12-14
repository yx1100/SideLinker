// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "SideLinker",
    platforms: [.macOS(.v27)],
    targets: [
        .target(name: "CGPrivate"),
        .executableTarget(
            name: "SideLinker",
            dependencies: ["CGPrivate"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SideLinkerTests",
            dependencies: ["SideLinker"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
