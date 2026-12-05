import Foundation

/// 모양을 미리 모르는 JSON (claude -p 이벤트, Dooray 응답).
enum JSONValue: Decodable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    var stringValue: String? { if case .string(let s) = self { s } else { nil } }
    var intValue: Int? { if case .int(let i) = self { i } else { nil } }
    var boolValue: Bool? { if case .bool(let b) = self { b } else { nil } }
    var arrayValue: [JSONValue]? { if case .array(let a) = self { a } else { nil } }
    var objectValue: [String: JSONValue]? { if case .object(let o) = self { o } else { nil } }
}

/// 설정 화면에서 Keychain 에 저장한 토큰·키 (.env·환경변수는 읽지 않음).
enum Secrets {
    static func lookup(_ name: String) -> String? {
        guard let v = Keychain.get(account: name), !v.isEmpty else { return nil }
        return v
    }
}

/// Claude Code 에 사용자 범위(`claude mcp add --scope user`)로 등록된 MCP 서버.
/// 앱은 MCP 를 직접 연결하지 않고, 필요할 때 `claude -p` 가 이 서버들을 쓰게 허용만 한다.
enum ClaudeMCPServers {
    static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
    }

    static func userScoped() -> [String] {
        guard let data = try? Data(contentsOf: configURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = obj["mcpServers"] as? [String: Any] else { return [] }
        return servers.keys.sorted()
    }
}
