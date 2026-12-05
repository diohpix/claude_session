import Foundation
import MCP

/// 연결된 MCP 서버의 도구들을 Claude 에게 tool 로 제공하고,
/// Claude 가 요청한 도구를 앱이 직접 실행하는 루프를 돌린다.
@MainActor
enum ConversationEngine {
    struct Outcome {
        enum Result { case success(String), failure(String) }
        var result: Result
        /// 성공 시: 이번 턴까지 포함한 전체 API 대화 기록
        var apiMessages: [Value]
        var toolCalls: [ToolCallRecord]
        /// 성공한 도구 호출의 원본 결과 (문서 원문 저장용)
        var toolOutputs: [(record: ToolCallRecord, text: String)]
        var partialText: String
        /// claude -p 세션 ID (CLI 방식일 때)
        var sessionID: String? = nil
        /// codex exec 세션 ID (Codex 를 쓴 경우)
        var codexSessionID: String? = nil
    }

    static let maxTurns = 25

    static let systemPrompt = """
    당신은 사용자의 업무 데이터를 모아 정리해 주는 비서입니다.
    - 제공된 도구(MCP 서버의 도구)를 사용해 필요한 데이터를 직접 조회하세요. 추측하지 말고, 데이터가 부족하면 도구를 더 호출하세요.
    - 최종 답변은 한국어 Markdown 으로 작성하세요. 핵심 요약을 먼저 쓰고, 그다음 항목별로 정리하세요.
    - 조회한 데이터에 근거가 없는 내용은 쓰지 마세요. 조회에 실패한 부분이 있으면 그 사실을 밝히세요.
    - 개인정보(전화번호, 이메일, 주소 등)는 결과에 그대로 옮기지 말고 필요하면 마스킹하세요.
    """

    static func run(
        history: [Value],
        prompt: String,
        hub: MCPHub,
        onProgress: @escaping (String) -> Void
    ) async -> Outcome {
        var messages = history
        var toolCalls: [ToolCallRecord] = []
        var toolOutputs: [(record: ToolCallRecord, text: String)] = []
        var partial = ""

        func fail(_ message: String) -> Outcome {
            Outcome(result: .failure(message), apiMessages: history, toolCalls: toolCalls,
                    toolOutputs: toolOutputs, partialText: partial)
        }

        guard let apiKey = Placeholder.lookup(Keychain.anthropicAPIKey) else {
            return fail(ClaudeError.missingAPIKey.localizedDescription)
        }
        let claude = ClaudeClient(apiKey: apiKey)

        // MCP 도구 -> Claude tool 정의
        var routes: [String: (server: MCPServerConnection, tool: String)] = [:]
        var toolDefs: [Value] = []
        for server in hub.connectedServers {
            for tool in server.tools {
                let claudeName = claudeToolName(server: server.name, tool: tool.name, taken: Set(routes.keys))
                routes[claudeName] = (server, tool.name)
                toolDefs.append(.object([
                    "name": .string(claudeName),
                    "description": .string("[\(server.name)] " + (tool.description ?? tool.title ?? tool.name)),
                    "input_schema": normalizedSchema(tool.inputSchema),
                ]))
            }
        }

        // 날짜는 시스템 프롬프트가 아니라 사용자 메시지에 붙여서 프롬프트 캐시가 유지되게 한다.
        let today = Date().formatted(.iso8601.year().month().day())
        let userText = history.isEmpty ? "(오늘 날짜: \(today))\n\n\(prompt)" : prompt
        messages.append(.object(["role": "user", "content": .string(userText)]))

        do {
            for turn in 1...maxTurns {
                try Task.checkCancellation()
                onProgress(turn == 1 ? "Claude 에게 요청하는 중…" : "Claude 가 결과를 검토하는 중… (\(turn))")
                let response = try await claude.createMessage(system: systemPrompt, messages: messages, tools: toolDefs)
                let content = response["content"]?.arrayValue ?? []
                // thinking 블록 등을 포함한 content 를 수정 없이 그대로 다시 보낸다.
                messages.append(.object(["role": "assistant", "content": .array(content)]))

                let blocks = content.compactMap(\.objectValue)
                let text = blocks
                    .filter { $0["type"]?.stringValue == "text" }
                    .compactMap { $0["text"]?.stringValue }
                    .joined(separator: "\n")
                if !text.isEmpty { partial = text }

                switch response["stop_reason"]?.stringValue {
                case "tool_use":
                    var results: [Value] = []
                    for use in blocks where use["type"]?.stringValue == "tool_use" {
                        try Task.checkCancellation()
                        let (result, record, output) = await runTool(use, routes: routes, onProgress: onProgress)
                        results.append(result)
                        if let record {
                            toolCalls.append(record)
                            if !record.isError { toolOutputs.append((record, output)) }
                        }
                    }
                    // 모든 tool_result 는 하나의 user 메시지로 보낸다.
                    messages.append(.object(["role": "user", "content": .array(results)]))

                case "refusal":
                    return fail("Claude 가 이 요청을 처리하지 않았습니다 (refusal). 요청 내용을 바꿔 다시 시도하세요.")

                case "max_tokens":
                    return Outcome(result: .success(text + "\n\n> ⚠️ 응답이 최대 길이에 도달해 잘렸습니다."),
                                   apiMessages: messages, toolCalls: toolCalls,
                                   toolOutputs: toolOutputs, partialText: text)

                case "pause_turn":
                    continue

                default: // end_turn, stop_sequence
                    return Outcome(result: .success(text), apiMessages: messages, toolCalls: toolCalls,
                                   toolOutputs: toolOutputs, partialText: text)
                }
            }
            return fail("도구 호출이 \(maxTurns)회를 넘어 중단했습니다. 요청 범위를 좁혀 보세요.")
        } catch is CancellationError {
            return fail("취소했습니다.")
        } catch {
            return fail(error.localizedDescription)
        }
    }

    private static func runTool(
        _ use: [String: Value],
        routes: [String: (server: MCPServerConnection, tool: String)],
        onProgress: (String) -> Void
    ) async -> (Value, ToolCallRecord?, String) {
        let id = use["id"]?.stringValue ?? ""
        let name = use["name"]?.stringValue ?? ""
        let input = use["input"]?.objectValue

        guard let route = routes[name] else {
            return (toolResult(id: id, text: "알 수 없는 도구입니다: \(name)", isError: true), nil, "")
        }
        onProgress("\(route.server.name) › \(route.tool) 호출 중…")
        do {
            let r = try await route.server.callTool(name: route.tool, arguments: input)
            return (toolResult(id: id, text: r.text, isError: r.isError),
                    ToolCallRecord(server: route.server.name, tool: route.tool, isError: r.isError), r.text)
        } catch {
            return (toolResult(id: id, text: "도구 실행 실패: \(error.localizedDescription)", isError: true),
                    ToolCallRecord(server: route.server.name, tool: route.tool, isError: true), "")
        }
    }

    // MARK: - Helpers

    private static func toolResult(id: String, text: String, isError: Bool) -> Value {
        var obj: [String: Value] = [
            "type": "tool_result",
            "tool_use_id": .string(id),
            "content": .string(text),
        ]
        if isError { obj["is_error"] = true }
        return .object(obj)
    }

    /// Claude tool 이름 규칙(영숫자, _, -, 최대 64자)에 맞게 "서버__도구" 형태로 만든다.
    static func claudeToolName(server: String, tool: String, taken: Set<String>) -> String {
        func clean(_ s: String) -> String {
            String(s.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" })
        }
        var base = String((clean(server) + "__" + clean(tool)).prefix(64))
        var n = 2
        while taken.contains(base) {
            let suffix = "_\(n)"
            base = String(base.prefix(64 - suffix.count)) + suffix
            n += 1
        }
        return base
    }

    static func normalizedSchema(_ schema: Value) -> Value {
        guard var obj = schema.objectValue else {
            return ["type": "object", "properties": [:]]
        }
        if obj["type"] == nil { obj["type"] = "object" }
        if obj["properties"] == nil { obj["properties"] = [:] }
        return .object(obj)
    }
}
