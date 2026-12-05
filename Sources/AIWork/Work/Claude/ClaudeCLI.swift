import Foundation
import MCP

/// Claude Code CLI (`claude -p`) 로 Claude 를 호출한다.
/// - 로그인된 Claude Code 계정을 사용한다 (API 키 불필요).
/// - 기본 도구(파일/Bash 등)는 끄고, 사용자 설정·훅도 읽지 않는다.
///   (계획 세션처럼 코드를 봐야 할 때만 읽기 전용 도구 `Read/Grep/Glob` 를 켜고 `--add-dir` 로 폴더를 허용한다)
/// - MCP 서버를 넘기면 그 서버의 도구만 허용한다.
/// - 이어서 질문할 때는 `--resume <session_id>` 로 같은 대화를 이어 간다.
///   (세션은 실행 디렉터리 기준으로 저장되므로 항상 같은 `cwd` 로 실행해야 한다)
enum ClaudeCLI {
    static let pathKey = "claudeCLIPath"
    static let modelKey = "claudeCLIModel"

    struct Request {
        var prompt: String
        var systemPrompt: String
        var resumeSessionID: String?
        var cwd: URL
        var persistSession: Bool
        var mcpConfigPath: String?
        var mcpServerNames: [String] = []
        /// 읽을 수 있게 할 폴더 (지정하면 읽기 전용 도구를 켠다)
        var readableDirectories: [URL] = []
        /// 비우면 설정의 모델
        var model: String? = nil
    }

    static let readOnlyTools = ["Read", "Grep", "Glob"]

    struct Result {
        var text: String
        var sessionID: String?
        var toolCalls: [ToolCallRecord]
        var toolOutputs: [(record: ToolCallRecord, text: String)]
    }

    static func run(_ req: Request, onProgress: @escaping @MainActor (String) -> Void) async throws -> Result {
        var args = [
            "-p",
            "--output-format", "stream-json",
            "--verbose",
            "--tools", req.readableDirectories.isEmpty ? "" : readOnlyTools.joined(separator: ","),
            "--setting-sources", "",
            "--append-system-prompt", req.systemPrompt,
            "--strict-mcp-config",
        ]
        if let model = req.model.flatMap({ $0.isEmpty ? nil : $0 }) ?? UserDefaults.standard.string(forKey: modelKey), !model.isEmpty {
            args += ["--model", model]
        }
        var allowed: [String] = []
        if let config = req.mcpConfigPath, !req.mcpServerNames.isEmpty {
            args += ["--mcp-config", config]
            allowed += req.mcpServerNames.map { "mcp__\($0)" }
        }
        if !req.readableDirectories.isEmpty {
            args += ["--add-dir"] + req.readableDirectories.map(\.path)
            allowed += readOnlyTools
        }
        if !allowed.isEmpty { args += ["--allowedTools"] + allowed }
        if let session = req.resumeSessionID { args += ["--resume", session] }
        if !req.persistSession { args.append("--no-session-persistence") }

        let process = Process()
        let customPath = UserDefaults.standard.string(forKey: pathKey).flatMap { $0.isEmpty ? nil : $0 }
        if let customPath {
            process.executableURL = URL(fileURLWithPath: (customPath as NSString).expandingTildeInPath)
            process.arguments = args
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["claude"] + args
        }
        try? FileManager.default.createDirectory(at: req.cwd, withIntermediateDirectories: true)
        process.currentDirectoryURL = req.cwd

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ShellEnvironment.loginPATH
        // API 키가 있으면 CLI 가 로그인 계정 대신 API 키로 과금하므로 넘기지 않는다.
        env.removeValue(forKey: "ANTHROPIC_API_KEY")
        // mcp.json 의 ${NAME} 은 Claude Code 가 환경변수로 치환한다 → Keychain 값을 넘겨 준다.
        for name in req.mcpServerNames.isEmpty ? [] : secretNames(in: req.mcpConfigPath) {
            if let v = Placeholder.lookup(name) { env[name] = v }
        }
        process.environment = env

        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let errBuffer = StderrBuffer()
        stderr.fileHandleForReading.readabilityHandler = { errBuffer.append($0.availableData) }

        do {
            try process.run()
        } catch {
            throw CLIError.launch(error.localizedDescription)
        }

        // 프롬프트는 stdin 으로 (길이 제한 없음)
        let input = stdin.fileHandleForWriting
        DispatchQueue.global().async {
            input.write(Data(req.prompt.utf8))
            try? input.close()
        }

        return try await withTaskCancellationHandler {
            var pending: [String: ToolCallRecord] = [:]
            var toolCalls: [ToolCallRecord] = []
            var outputs: [(record: ToolCallRecord, text: String)] = []
            var finalText: String?
            var sessionID: String?
            var failure: String?

            for try await line in stdout.fileHandleForReading.bytes.lines {
                guard let data = line.data(using: .utf8),
                      let event = (try? JSONDecoder().decode(Value.self, from: data))?.objectValue else { continue }
                if let s = event["session_id"]?.stringValue { sessionID = s }

                switch event["type"]?.stringValue {
                case "assistant":
                    for block in event["message"]?.objectValue?["content"]?.arrayValue ?? [] {
                        guard let b = block.objectValue, b["type"]?.stringValue == "tool_use",
                              let id = b["id"]?.stringValue, let name = b["name"]?.stringValue else { continue }
                        let (server, tool) = splitToolName(name)
                        let record = ToolCallRecord(server: server, tool: tool, isError: false)
                        pending[id] = record
                        await onProgress("\(server) › \(tool) 호출 중…")
                    }
                case "user":
                    for block in event["message"]?.objectValue?["content"]?.arrayValue ?? [] {
                        guard let b = block.objectValue, b["type"]?.stringValue == "tool_result",
                              let id = b["tool_use_id"]?.stringValue, var record = pending.removeValue(forKey: id) else { continue }
                        record.isError = b["is_error"]?.boolValue ?? false
                        toolCalls.append(record)
                        if !record.isError { outputs.append((record, toolResultText(b["content"]))) }
                        await onProgress("Claude 가 결과를 검토하는 중…")
                    }
                case "result":
                    let isError = event["is_error"]?.boolValue ?? false
                    if event["subtype"]?.stringValue == "success", !isError {
                        finalText = event["result"]?.stringValue ?? ""
                    } else {
                        failure = event["result"]?.stringValue
                            ?? event["subtype"]?.stringValue
                            ?? "알 수 없는 오류"
                    }
                default:
                    break
                }
            }
            process.waitUntilExit()
            try Task.checkCancellation()

            if let finalText {
                return Result(text: finalText, sessionID: sessionID, toolCalls: toolCalls, toolOutputs: outputs)
            }
            var message = failure ?? "claude 가 결과 없이 종료됐습니다 (종료 코드 \(process.terminationStatus))."
            let err = errBuffer.tail
            if !err.isEmpty { message += "\n" + err }
            if err.contains("command not found") || err.contains("No such file") {
                message = "claude 명령을 찾지 못했습니다. 설정에서 claude 경로를 지정하세요.\n" + err
            }
            throw CLIError.failed(message)
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    /// "mcp__dooray__get_page" → ("dooray", "get_page")
    private static func splitToolName(_ name: String) -> (String, String) {
        let parts = name.components(separatedBy: "__")
        if parts.count >= 3, parts[0] == "mcp" {
            return (parts[1], parts[2...].joined(separator: "__"))
        }
        return ("claude", name)
    }

    private static func toolResultText(_ content: Value?) -> String {
        if let s = content?.stringValue { return s }
        return (content?.arrayValue ?? [])
            .compactMap { $0.objectValue?["text"]?.stringValue }
            .joined(separator: "\n")
    }

    private static func secretNames(in configPath: String?) -> [String] {
        guard let configPath, let file = try? MCPConfigFile.load(from: configPath) else { return [] }
        return Array(Set(file.mcpServers.values.flatMap(\.placeholderNames)))
    }

    enum CLIError: LocalizedError {
        case launch(String)
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .launch(let m): return "claude 를 실행하지 못했습니다: \(m)"
            case .failed(let m): return "claude -p 실패: \(m)"
            }
        }
    }
}
