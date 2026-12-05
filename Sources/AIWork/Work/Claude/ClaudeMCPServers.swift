import Foundation

/// Claude Code 에 등록된 MCP 서버. 앱은 MCP 를 직접 연결하지 않고, 필요할 때 `claude -p` 가 이 서버들을 쓰게 허용만 한다.
/// - 사용자 범위로 등록한 서버 (`claude mcp add --scope user`, ~/.claude.json 의 mcpServers)
/// - claude.ai 커넥터 (연결된 것만, `claude mcp list` 로 확인해 이름만 기억)
/// Claude Code 는 신뢰한 폴더에서만 MCP 서버를 띄우므로 실행 폴더가 신뢰돼 있어야 한다.
@MainActor
enum ClaudeMCPServers {
    static let connectorsKey = "claudeConnectors"
    static let connectorsChanged = Notification.Name("AIWork.claudeConnectorsChanged")

    static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
    }

    private static func config() -> [String: Any]? {
        guard let data = try? Data(contentsOf: configURL) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func userScoped() -> [String] {
        ((config()?["mcpServers"] as? [String: Any])?.keys).map { $0.sorted() } ?? []
    }

    /// 마지막으로 확인한 연결된 claude.ai 커넥터 이름 ("claude.ai Atlassian")
    static var connectors: [String] {
        UserDefaults.standard.stringArray(forKey: connectorsKey) ?? []
    }

    /// `--allowedTools mcp__<이름>` 에 넣을 서버 이름들. 커넥터는 "claude.ai Atlassian" → "claude_ai_Atlassian".
    static func allowedServerNames() -> [String] {
        userScoped() + connectors.map(toolPrefixName)
    }

    static func toolPrefixName(_ name: String) -> String {
        String(name.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" })
    }

    /// 폴더를 Claude Code 에서 신뢰했는지. 가장 가까운 폴더(자신 → 상위)에 적힌 값을 따른다
    /// (예: /Users 를 신뢰해도 홈 폴더가 "신뢰 안 함" 이면 그 아래는 신뢰 안 함).
    static func isTrusted(_ directory: URL) -> Bool {
        guard let projects = config()?["projects"] as? [String: Any] else { return false }
        var path = directory.standardizedFileURL.path
        while true {
            if let entry = projects[path] as? [String: Any], let trusted = entry["hasTrustDialogAccepted"] as? Bool { return trusted }
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path || parent.isEmpty { return false }
            path = parent
        }
    }

    private static var refreshing: Task<Void, Never>?

    /// `claude mcp list` 로 연결된 claude.ai 커넥터를 다시 확인한다 (수 초 걸림). 이름만 저장하고 주소 등은 버린다.
    static func refreshConnectors() async {
        if let refreshing { return await refreshing.value }
        let task = Task {
            if let names = await listConnectors() {
                UserDefaults.standard.set(names, forKey: connectorsKey)
                NotificationCenter.default.post(name: connectorsChanged, object: nil)
            }
        }
        refreshing = task
        await task.value
        refreshing = nil
    }

    private nonisolated static func listConnectors() async -> [String]? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                let customPath = UserDefaults.standard.string(forKey: ClaudeCLI.pathKey).flatMap { $0.isEmpty ? nil : $0 }
                if let customPath {
                    process.executableURL = URL(fileURLWithPath: (customPath as NSString).expandingTildeInPath)
                    process.arguments = ["mcp", "list"]
                } else {
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    process.arguments = ["claude", "mcp", "list"]
                }
                // 프로젝트·로컬 범위 서버가 끼지 않게 빈 폴더에서 실행
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aiwork-mcp-list", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                process.currentDirectoryURL = dir
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = ShellEnvironment.loginPATH
                env.removeValue(forKey: "ANTHROPIC_API_KEY")
                process.environment = env
                let out = Pipe()
                process.standardOutput = out
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch { return continuation.resume(returning: nil) }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { return continuation.resume(returning: nil) }
                // "claude.ai Atlassian: https://… - ✔ Connected"
                let names = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line -> String? in
                    guard line.hasPrefix("claude.ai "), line.contains("Connected"), !line.contains("Needs"),
                          let colon = line.range(of: ": ") else { return nil }
                    return String(line[..<colon.lowerBound])
                }
                continuation.resume(returning: names)
            }
        }
    }
}
