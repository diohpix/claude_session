import Foundation
import MCP

struct ToolCallRecord: Codable, Hashable {
    var server: String
    var tool: String
    var isError: Bool
}

/// 화면에 표시하는 메시지.
struct ChatMessage: Codable, Identifiable, Hashable {
    enum Role: String, Codable { case user, assistant, error }

    var id = UUID()
    var role: Role
    var text: String
    var date = Date()
    var toolCalls: [ToolCallRecord] = []
}

/// 문서 하나에 대한 Claude 대화. 화면용 메시지와 API 대화 기록을 따로 저장한다.
/// (분석 요청처럼 원문 전체가 들어간 메시지는 화면에는 짧게 보여 준다.)
struct Conversation: Codable {
    var messages: [ChatMessage] = []
    /// Claude Messages API 에 그대로 다시 보낼 messages 배열 (thinking 블록 포함, 수정하지 않음).
    var apiMessages: [Value] = []
    /// claude -p 로 이어서 질문할 때 쓰는 세션 ID
    var cliSessionID: String?
    /// codex exec 로 이어서 질문할 때 쓰는 세션(thread) ID
    var codexSessionID: String?
    /// 이어서 질문할 대화가 있는지 (어느 AI 든)
    var canContinue: Bool { cliSessionID != nil || codexSessionID != nil || !apiMessages.isEmpty }

    var markdown: String {
        messages.map { m in
            switch m.role {
            case .user:
                return "> **질문** (\(m.date.koShort))\n> "
                    + m.text.replacingOccurrences(of: "\n", with: "\n> ")
            case .assistant: return m.text
            case .error: return "> ⚠️ \(m.text)"
            }
        }.joined(separator: "\n\n---\n\n")
    }
}
