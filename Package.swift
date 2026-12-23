// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PassRat",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "PassRatCore"),
        .executableTarget(name: "PassRat", dependencies: ["PassRatCore"]),
        .testTarget(name: "PassRatCoreTests", dependencies: ["PassRatCore"]),
    ]
)
