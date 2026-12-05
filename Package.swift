// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AIWork",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "AIWork", path: "Sources/AIWork")
    ]
)
