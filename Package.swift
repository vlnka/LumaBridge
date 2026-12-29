// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LumaBridge",
    platforms: [.macOS("27.3")],
    targets: [
        .executableTarget(name: "LumaBridge"),
        .testTarget(name: "LumaBridgeTests", dependencies: ["LumaBridge"])
    ]
)
