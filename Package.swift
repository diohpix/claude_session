// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AIWork",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "AIWork",
            path: "Sources/AIWork",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
