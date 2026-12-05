// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AIWork",
    platforms: [.macOS(.v14)],
    dependencies: [
        // MCP 서버에서 문서를 가져오는 경로 (mcp.json 의 documentRules, Anthropic API 방식 분석)
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.1"),
        // swift-log 1.17+ 는 Swift 6.3 이상이 필요해서 Xcode 26.0(Swift 6.2) 호환 버전으로 고정
        .package(url: "https://github.com/apple/swift-log.git", "1.5.0"..<"1.17.0"),
    ],
    targets: [
        .executableTarget(
            name: "AIWork",
            dependencies: [.product(name: "MCP", package: "swift-sdk")],
            path: "Sources/AIWork",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
