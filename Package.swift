// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LogiBar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "LogiBar"),
        .testTarget(name: "LogiBarTests", dependencies: ["LogiBar"])
    ]
)
