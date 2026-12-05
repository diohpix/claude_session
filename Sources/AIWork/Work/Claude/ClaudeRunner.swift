import Foundation

/// Claude 호출 방식 선택: Claude Code CLI(`claude -p`, 기본) 또는 Anthropic API.
enum ClaudeBackend: String, CaseIterable, Identifiable {
    case cli, api
    var id: String { rawValue }
    var label: String {
        switch self {
        case .cli: return "Claude Code CLI (claude -p)"
        case .api: return "Anthropic API"
        }
    }

}

@MainActor
enum ClaudeRunner {
    static let backendKey = "claudeBackend"

    static var backend: ClaudeBackend {
        UserDefaults.standard.string(forKey: backendKey).flatMap(ClaudeBackend.init) ?? .cli
    }

    /// - conversation: 이어서 질문할 대화 (nil 이면 새 대화)
    /// - cwd: CLI 세션이 저장되는 기준 디렉터리 (같은 대화는 항상 같은 cwd)
    /// - persist: 이어서 질문할 수 있게 세션을 남길지
    /// - useMCP: MCP 서버 도구를 Claude 에게 줄지
    /// - readableDirectories: CLI 방식에서 읽기 전용 도구(Read/Grep/Glob)로 읽게 할 폴더 (API 방식은 무시)
    static func run(
        prompt: String,
        conversation: Conversation?,
        cwd: URL,
        hub: MCPHub,
        persist: Bool,
        useMCP: Bool,
        readableDirectories: [URL] = [],
        model: String? = nil,
        stage: AIStage? = nil,
        onProgress: @escaping @MainActor (String) -> Void
    ) async -> ConversationEngine.Outcome {
        // 단계별 설정: Codex 를 고른 단계는 codex exec (읽기 전용), 모델은 단계 설정 → 인자 → Claude 기본
        if let stage, stage.provider == .codex {
            return await runCodex(prompt: prompt, conversation: conversation, cwd: cwd, persist: persist,
                                  model: stage.model, onProgress: onProgress)
        }
        let model = stage?.model ?? model
        switch backend {
        case .api:
            return await ConversationEngine.run(
                history: conversation?.apiMessages ?? [], prompt: prompt,
                hub: useMCP ? hub : MCPHub(), onProgress: onProgress)

        case .cli:
            let resume = conversation?.cliSessionID
            let today = Date().formatted(.iso8601.year().month().day())
            let fullPrompt = resume == nil ? "(오늘 날짜: \(today))\n\n\(prompt)" : prompt
            let servers = useMCP && FileManager.default.fileExists(atPath: hub.configPath)
                ? hub.servers.map(\.name) : []
            onProgress("claude -p 실행 중…")
            do {
                let r = try await ClaudeCLI.run(
                    .init(prompt: fullPrompt,
                          systemPrompt: ConversationEngine.systemPrompt,
                          resumeSessionID: resume,
                          cwd: cwd,
                          persistSession: persist,
                          mcpConfigPath: servers.isEmpty ? nil : hub.configPath,
                          mcpServerNames: servers,
                          readableDirectories: readableDirectories,
                          model: model),
                    onProgress: onProgress)
                return .init(result: .success(r.text), apiMessages: [], toolCalls: r.toolCalls,
                             toolOutputs: r.toolOutputs, partialText: r.text, sessionID: r.sessionID)
            } catch is CancellationError {
                return .init(result: .failure("취소했습니다."), apiMessages: [], toolCalls: [],
                             toolOutputs: [], partialText: "")
            } catch {
                return .init(result: .failure(error.localizedDescription), apiMessages: [], toolCalls: [],
                             toolOutputs: [], partialText: "")
            }
        }
    }

    private static func runCodex(prompt: String, conversation: Conversation?, cwd: URL, persist: Bool,
                                 model: String?, onProgress: @escaping @MainActor (String) -> Void) async -> ConversationEngine.Outcome {
        let resume = conversation?.codexSessionID
        let today = Date().formatted(.iso8601.year().month().day())
        // 처음이면 MyDog 의 지침과 날짜를 앞에 붙인다.
        var fullPrompt = prompt
        if resume == nil {
            // 다른 AI 로 하던 대화를 Codex 로 이어 가면 앞 대화 내용을 함께 넘긴다
            if let previous = conversation?.markdown, !previous.isEmpty {
                fullPrompt = "<previous_conversation>\n\(previous.suffix(60_000))\n</previous_conversation>\n\n" + fullPrompt
            }
            fullPrompt = "\(ConversationEngine.systemPrompt)\n\n(오늘 날짜: \(today))\n\n" + fullPrompt
        }
        onProgress("codex exec 실행 중…")
        do {
            let r = try await CodexCLI.run(.init(prompt: fullPrompt, resumeSessionID: resume, cwd: cwd,
                                                 persistSession: persist, model: model),
                                           onProgress: onProgress)
            return .init(result: .success(r.text), apiMessages: conversation?.apiMessages ?? [], toolCalls: r.toolCalls,
                         toolOutputs: [], partialText: r.text, sessionID: nil, codexSessionID: r.sessionID)
        } catch is CancellationError {
            return .init(result: .failure("취소했습니다."), apiMessages: [], toolCalls: [], toolOutputs: [], partialText: "")
        } catch {
            return .init(result: .failure(error.localizedDescription), apiMessages: [], toolCalls: [],
                         toolOutputs: [], partialText: "")
        }
    }
}
