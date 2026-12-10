// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "EchoBar",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "EchoBar", path: "Sources/EchoBar")
    ]
)
