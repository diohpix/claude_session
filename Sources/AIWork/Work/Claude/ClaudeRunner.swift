import Foundation

@MainActor
enum ClaudeRunner {
    struct Outcome {
        enum Result { case success(String), failure(String) }
        var result: Result
        var toolCalls: [ToolCallRecord]
        /// 성공한 도구 호출의 원본 결과 (문서 원문 저장용)
        var toolOutputs: [(record: ToolCallRecord, text: String)]
        var partialText: String
        /// claude -p 세션 ID
        var sessionID: String? = nil
        /// codex exec 세션 ID (Codex 를 쓴 경우)
        var codexSessionID: String? = nil

        static func failure(_ message: String) -> Outcome {
            .init(result: .failure(message), toolCalls: [], toolOutputs: [], partialText: "")
        }
    }

    static let systemPrompt = """
    당신은 사용자의 업무 데이터를 모아 정리해 주는 비서입니다.
    - 제공된 도구(MCP 서버의 도구)를 사용해 필요한 데이터를 직접 조회하세요. 추측하지 말고, 데이터가 부족하면 도구를 더 호출하세요.
    - 최종 답변은 한국어 Markdown 으로 작성하세요. 핵심 요약을 먼저 쓰고, 그다음 항목별로 정리하세요.
    - 조회한 데이터에 근거가 없는 내용은 쓰지 마세요. 조회에 실패한 부분이 있으면 그 사실을 밝히세요.
    - 개인정보(전화번호, 이메일, 주소 등)는 결과에 그대로 옮기지 말고 필요하면 마스킹하세요.
    """

    /// - conversation: 이어서 질문할 대화 (nil 이면 새 대화)
    /// - cwd: CLI 세션이 저장되는 기준 디렉터리 (같은 대화는 항상 같은 cwd)
    /// - persist: 이어서 질문할 수 있게 세션을 남길지
    /// - useMCP: Claude Code 에 등록된 MCP 서버(사용자 범위 · claude.ai 커넥터)의 도구를 쓰게 할지
    /// - readableDirectories: 읽기 전용 도구(Read/Grep/Glob)로 읽게 할 폴더
    static func run(
        prompt: String,
        conversation: Conversation?,
        cwd: URL,
        persist: Bool,
        useMCP: Bool,
        readableDirectories: [URL] = [],
        model: String? = nil,
        stage: AIStage? = nil,
        onProgress: @escaping @MainActor (String) -> Void
    ) async -> Outcome {
        // 단계별 설정: Codex 를 고른 단계는 codex exec (읽기 전용), 모델은 단계 설정 → 인자 → Claude 기본
        if let stage, stage.provider == .codex {
            return await runCodex(prompt: prompt, conversation: conversation, cwd: cwd, persist: persist,
                                  model: stage.model, onProgress: onProgress)
        }
        let model = stage?.model ?? model
        let resume = conversation?.cliSessionID
        let today = Date().formatted(.iso8601.year().month().day())
        let fullPrompt = resume == nil ? "(오늘 날짜: \(today))\n\n\(prompt)" : prompt
        onProgress("claude -p 실행 중…")
        do {
            let r = try await ClaudeCLI.run(
                .init(prompt: fullPrompt,
                      systemPrompt: systemPrompt,
                      resumeSessionID: resume,
                      cwd: cwd,
                      persistSession: persist,
                      mcpServerNames: useMCP ? ClaudeMCPServers.allowedServerNames() : [],
                      readableDirectories: readableDirectories,
                      model: model),
                onProgress: onProgress)
            return .init(result: .success(r.text), toolCalls: r.toolCalls,
                         toolOutputs: r.toolOutputs, partialText: r.text, sessionID: r.sessionID)
        } catch is CancellationError {
            return .failure("취소했습니다.")
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    private static func runCodex(prompt: String, conversation: Conversation?, cwd: URL, persist: Bool,
                                 model: String?, onProgress: @escaping @MainActor (String) -> Void) async -> Outcome {
        let resume = conversation?.codexSessionID
        let today = Date().formatted(.iso8601.year().month().day())
        // 처음이면 MyDog 의 지침과 날짜를 앞에 붙인다.
        var fullPrompt = prompt
        if resume == nil {
            // 다른 AI 로 하던 대화를 Codex 로 이어 가면 앞 대화 내용을 함께 넘긴다
            if let previous = conversation?.markdown, !previous.isEmpty {
                fullPrompt = "<previous_conversation>\n\(previous.suffix(60_000))\n</previous_conversation>\n\n" + fullPrompt
            }
            fullPrompt = "\(systemPrompt)\n\n(오늘 날짜: \(today))\n\n" + fullPrompt
        }
        onProgress("codex exec 실행 중…")
        do {
            let r = try await CodexCLI.run(.init(prompt: fullPrompt, resumeSessionID: resume, cwd: cwd,
                                                 persistSession: persist, model: model),
                                           onProgress: onProgress)
            return .init(result: .success(r.text), toolCalls: r.toolCalls,
                         toolOutputs: [], partialText: r.text, sessionID: nil, codexSessionID: r.sessionID)
        } catch is CancellationError {
            return .failure("취소했습니다.")
        } catch {
            return .failure(error.localizedDescription)
        }
    }
}
