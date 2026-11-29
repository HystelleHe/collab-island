// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "CollabIslandNative",
    platforms: [.macOS(.v14)],
    targets: [
        // DynamicNotchKit (MIT, github.com/MrKai77/DynamicNotchKit)，直接用源码，去掉了文档插件依赖
        .target(name: "DynamicNotchKit", path: "vendor-src/Sources/DynamicNotchKit"),
        .target(name: "CollabMCP", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "CollabIsland", dependencies: ["DynamicNotchKit", "CollabMCP"], path: "Sources/CollabIsland",
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "collab-hook", dependencies: ["CollabMCP"], path: "Sources/CollabHook",
                          swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
