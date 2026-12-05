import Foundation

/// Codex CLI (`codex exec`) 로 분석·계획·리뷰를 돌린다.
/// - 로그인된 Codex 계정(ChatGPT)을 쓴다.
/// - 항상 읽기 전용 샌드박스 (`--sandbox read-only`): 파일을 읽고 명령으로 살펴볼 수만 있고 고치지 못한다.
/// - 이어서 질문할 때는 `codex exec resume <thread_id>` 로 같은 대화를 이어 간다.
enum CodexCLI {
    static let pathKey = "codexCLIPath"

    struct Request {
        var prompt: String
        var resumeSessionID: String?
        var cwd: URL
        var persistSession: Bool
        var model: String?
    }

    struct Result {
        var text: String
        var sessionID: String?
        var toolCalls: [ToolCallRecord]
    }

    static func run(_ req: Request, onProgress: @escaping @MainActor (String) -> Void) async throws -> Result {
        var args = ["exec"]
        if let resume = req.resumeSessionID { args += ["resume", resume] }
        args += ["--json", "--skip-git-repo-check"]
        // resume 에는 --sandbox / -C 가 없다 (처음 세션 설정을 이어 씀)
        if req.resumeSessionID == nil { args += ["--sandbox", "read-only", "-C", req.cwd.path] }
        if !req.persistSession { args.append("--ephemeral") }
        if let model = req.model, !model.isEmpty { args += ["-m", model] }
        args.append("-")   // 프롬프트는 stdin 으로

        let process = Process()
        if let custom = UserDefaults.standard.string(forKey: pathKey), !custom.isEmpty {
            process.executableURL = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
            process.arguments = args
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["codex"] + args
        }
        try? FileManager.default.createDirectory(at: req.cwd, withIntermediateDirectories: true)
        process.currentDirectoryURL = req.cwd
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ShellEnvironment.loginPATH
        process.environment = env

        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let errBuffer = StderrBuffer()
        stderr.fileHandleForReading.readabilityHandler = { errBuffer.append($0.availableData) }

        do { try process.run() } catch { throw CodexError.launch(error.localizedDescription) }
        let input = stdin.fileHandleForWriting
        DispatchQueue.global().async {
            input.write(Data(req.prompt.utf8))
            try? input.close()
        }

        return try await withTaskCancellationHandler {
            var sessionID = req.resumeSessionID
            var lastMessage: String?
            var toolCalls: [ToolCallRecord] = []
            var failure: String?

            for try await line in stdout.fileHandleForReading.bytes.lines {
                guard let data = line.data(using: .utf8),
                      let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
                switch event["type"] as? String {
                case "thread.started":
                    sessionID = event["thread_id"] as? String ?? sessionID
                case "item.started":
                    if let item = event["item"] as? [String: Any], item["type"] as? String == "command_execution" {
                        let command = (item["command"] as? String ?? "").replacingOccurrences(of: "/bin/zsh -lc ", with: "")
                        await onProgress("codex › \(command.prefix(80))")
                    }
                case "item.completed":
                    guard let item = event["item"] as? [String: Any] else { break }
                    switch item["type"] as? String {
                    case "agent_message":
                        lastMessage = item["text"] as? String
                        await onProgress("Codex 가 정리하는 중…")
                    case "command_execution":
                        let failed = (item["exit_code"] as? Int).map { $0 != 0 } ?? false
                        toolCalls.append(ToolCallRecord(server: "codex", tool: "shell", isError: failed))
                    default: break
                    }
                case "turn.failed", "error":
                    failure = ((event["error"] as? [String: Any])?["message"] as? String)
                        ?? (event["message"] as? String) ?? failure
                default:
                    break
                }
            }
            process.waitUntilExit()
            try Task.checkCancellation()

            if process.terminationStatus == 0, let lastMessage, failure == nil {
                return Result(text: lastMessage, sessionID: sessionID, toolCalls: toolCalls)
            }
            var message = failure ?? "codex 가 결과 없이 종료됐습니다 (종료 코드 \(process.terminationStatus))."
            let err = errBuffer.tail
            if !err.isEmpty { message += "\n" + String(err.suffix(800)) }
            if err.contains("No such file") || err.contains("not found") {
                message = "codex 명령을 찾지 못했습니다. 설정에서 codex 경로를 지정하세요.\n" + err
            }
            throw CodexError.failed(message)
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    enum CodexError: LocalizedError {
        case launch(String)
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .launch(let m): return "codex 를 실행하지 못했습니다: \(m)"
            case .failed(let m): return "codex exec 실패: \(m)"
            }
        }
    }
}
