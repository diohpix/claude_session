import Foundation

/// Claude Code 세션 기록(jsonl)을 화면용 메시지로 읽는다.
/// (참고: AI Sessions 의 TranscriptParser)
enum SessionTranscript {
    static let maxMessageLength = 20_000

    static func messages(sessionID: String) -> [ChatMessage] {
        guard let url = ClaudeSessionMonitor.transcriptURL(sessionID: sessionID),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [] }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var out: [ChatMessage] = []

        for line in data.split(separator: 0x0A) {
            // 필요한 줄만 디코딩
            guard line.range(of: Data("\"type\":\"user\"".utf8)) != nil
                    || line.range(of: Data("\"type\":\"assistant\"".utf8)) != nil,
                  let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  obj["isSidechain"] as? Bool != true else { continue }
            let date = (obj["timestamp"] as? String).flatMap { iso.date(from: $0) } ?? Date()

            switch obj["type"] as? String {
            case "user":
                guard obj["isMeta"] as? Bool != true, let text = userText(obj), !isNoise(text) else { continue }
                out.append(ChatMessage(role: .user, text: limit(text), date: date))

            case "assistant":
                guard let msg = obj["message"] as? [String: Any],
                      let blocks = msg["content"] as? [[String: Any]] else { continue }
                var text = ""
                var tools: [ToolCallRecord] = []
                for b in blocks {
                    switch b["type"] as? String {
                    case "text":
                        if let t = b["text"] as? String, !t.isEmpty { text += text.isEmpty ? t : "\n\n" + t }
                    case "tool_use":
                        if let n = b["name"] as? String { tools.append(ToolCallRecord(server: n, tool: n, isError: false)) }
                    default:
                        break
                    }
                }
                guard !text.isEmpty || !tools.isEmpty else { continue }
                // 한 턴이 여러 줄로 기록되므로 연속된 응답은 하나로 합친다.
                if var last = out.last, last.role == .assistant {
                    if !text.isEmpty { last.text = limit(last.text.isEmpty ? text : last.text + "\n\n" + text) }
                    last.toolCalls += tools
                    out[out.count - 1] = last
                } else {
                    out.append(ChatMessage(role: .assistant, text: limit(text), date: date, toolCalls: tools))
                }

            default:
                continue
            }
        }
        return out
    }

    private static func userText(_ obj: [String: Any]) -> String? {
        guard let msg = obj["message"] as? [String: Any] else { return nil }
        if let s = msg["content"] as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let blocks = msg["content"] as? [[String: Any]] else { return nil }
        let joined = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    /// 슬래시 명령 출력 등 하네스가 끼워 넣은 줄
    private static func isNoise(_ text: String) -> Bool {
        if text.isEmpty { return true }
        return ["<local-command", "<command-", "<system-reminder>", "<task-notification>", "<bash-", "Caveat:", "This session is being continued"]
            .contains { text.hasPrefix($0) }
    }

    private static func limit(_ text: String) -> String {
        text.count > maxMessageLength ? String(text.prefix(maxMessageLength)) + "\n\n… (이하 생략)" : text
    }
}
