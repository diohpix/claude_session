import Foundation
import MCP

/// Claude Messages API 를 URLSession 으로 직접 호출한다 (Swift 용 공식 SDK 가 없음).
/// JSON 은 MCP SDK 의 `Value` 타입을 그대로 사용한다.
struct ClaudeClient {
    static let model = "claude-opus-5-5"
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    let apiKey: String
    var maxRetries = 2

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 900
        return URLSession(configuration: config)
    }()

    func createMessage(system: String, messages: [Value], tools: [Value]) async throws -> [String: Value] {
        var body: [String: Value] = [
            "model": .string(Self.model),
            "max_tokens": 16000,
            "system": .string(system),
            "messages": .array(messages),
            // 안전 분류기에 의해 거절되면 서버가 자동으로 대체 모델로 재시도한다.
            "fallbacks": "default",
        ]
        if !tools.isEmpty { body["tools"] = .array(tools) }

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        request.httpBody = try JSONEncoder().encode(Value.object(body))

        var attempt = 0
        while true {
            let (data, response) = try await Self.session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) {
                guard let obj = try JSONDecoder().decode(Value.self, from: data).objectValue else {
                    throw ClaudeError.invalidResponse
                }
                return obj
            }
            let retryable = status == 429 || status == 529 || status >= 500
            if retryable && attempt < maxRetries {
                attempt += 1
                let retryAfter = (response as? HTTPURLResponse)?
                    .value(forHTTPHeaderField: "retry-after").flatMap(Double.init) ?? pow(2, Double(attempt))
                try await Task.sleep(nanoseconds: UInt64(min(retryAfter, 30) * 1_000_000_000))
                continue
            }
            let message = (try? JSONDecoder().decode(Value.self, from: data))?
                .objectValue?["error"]?.objectValue?["message"]?.stringValue
                ?? String(decoding: data.prefix(500), as: UTF8.self)
            throw ClaudeError.http(status: status, message: message)
        }
    }
}

enum ClaudeError: LocalizedError {
    case missingAPIKey
    case invalidResponse
    case http(status: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "Anthropic API 키가 없습니다. 설정(⌘,)에서 입력하세요."
        case .invalidResponse: return "Claude 응답을 해석하지 못했습니다."
        case .http(let status, let message):
            switch status {
            case 401: return "API 키가 올바르지 않습니다 (401). \(message)"
            case 429: return "요청 한도를 초과했습니다 (429). 잠시 후 다시 시도하세요. \(message)"
            default: return "Claude API 오류 (\(status)): \(message)"
            }
        }
    }
}
