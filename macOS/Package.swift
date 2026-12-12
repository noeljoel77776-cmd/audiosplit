// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AudioSplit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "AudioSplitCore", targets: ["AudioSplitCore"]),
        .executable(name: "audiosplitd", targets: ["audiosplitd"]),
        .executable(name: "audiosplit-nm-host", targets: ["audiosplit-nm-host"]),
        .executable(name: "AudioSplit", targets: ["AudioSplitApp"]),
    ],
    targets: [
        .target(name: "AudioSplitCore"),
        .executableTarget(name: "audiosplitd", dependencies: ["AudioSplitCore"]),
        .executableTarget(name: "audiosplit-nm-host", dependencies: ["AudioSplitCore"]),
        .executableTarget(name: "AudioSplitApp", dependencies: ["AudioSplitCore"]),
        .testTarget(name: "AudioSplitCoreTests", dependencies: ["AudioSplitCore"]),
    ]
)
