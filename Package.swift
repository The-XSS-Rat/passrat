// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PassRat",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "PassRatCore"),
        .executableTarget(name: "PassRat", dependencies: ["PassRatCore"]),
        .executableTarget(name: "passrat-release", dependencies: ["PassRatCore"]),
        .testTarget(name: "PassRatCoreTests", dependencies: ["PassRatCore"], exclude: ["examples.json", "serial-example.json", "member-example.json", "mail-example.json"]),
        .testTarget(name: "PassRatTests", dependencies: ["PassRat", "PassRatCore"]),
    ]
)
