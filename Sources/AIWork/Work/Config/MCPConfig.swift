import Foundation

/// mcp.json 의 서버 하나에 대한 설정.
/// Claude Desktop / Claude Code 와 같은 `mcpServers` 형식을 따른다.
struct MCPServerConfig: Decodable, Equatable {
    var type: String?
    // stdio
    var command: String?
    var args: [String]?
    var env: [String: String]?
    // http
    var url: String?
    var headers: [String: String]?

    enum Transport { case stdio, http }

    var transport: Transport {
        switch type?.lowercased() {
        case "http", "streamable-http", "streamablehttp", "sse": return .http
        case "stdio": return .stdio
        default: return url != nil ? .http : .stdio
        }
    }

    /// `${NAME}` 형태로 참조된 비밀값 이름들.
    var placeholderNames: Set<String> {
        var values: [String] = []
        values += args ?? []
        values += env.map { Array($0.values) } ?? []
        values += headers.map { Array($0.values) } ?? []
        if let url { values.append(url) }
        if let command { values.append(command) }
        return Set(values.flatMap(Placeholder.names(in:)))
    }
}

struct MCPConfigFile: Decodable {
    var mcpServers: [String: MCPServerConfig]
    /// 문서 URL → MCP 도구 직접 호출 규칙 (MyDog 전용 확장)
    var documentRules: [DocumentRule]?

    static func load(from path: String) throws -> MCPConfigFile {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(MCPConfigFile.self, from: data)
    }
}

/// `${NAME}` 치환 유틸리티. 실제 값은 Keychain(우선) 또는 프로세스 환경변수에서 가져온다.
enum Placeholder {
    private static let regex = try! NSRegularExpression(pattern: #"\$\{([A-Za-z_][A-Za-z0-9_]*)\}"#)

    static func names(in text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// 치환에 실패한 이름이 있으면 `missing` 으로 돌려준다.
    static func resolve(_ text: String, lookup: (String) -> String?) -> (value: String, missing: [String]) {
        var result = text
        var missing: [String] = []
        for name in Set(names(in: text)) {
            if let value = lookup(name) {
                result = result.replacingOccurrences(of: "${\(name)}", with: value)
            } else {
                missing.append(name)
            }
        }
        return (result, missing)
    }

    /// 토큰·키는 설정 화면에서 저장한 Keychain 값만 쓴다 (.env·환경변수는 읽지 않음).
    static func lookup(_ name: String) -> String? {
        guard let v = Keychain.get(account: name), !v.isEmpty else { return nil }
        return v
    }
}

/// 문서 URL 을 어떤 MCP 도구로 가져올지 정하는 규칙.
///
/// ```json
/// "documentRules": [{
///   "match": "/wiki/(?<wikiId>[0-9]+)/(?<pageId>[0-9]+)",
///   "server": "dooray",
///   "tool": "get_wiki_page",
///   "arguments": { "wikiId": "{wikiId}", "pageId": "{pageId}" }
/// }]
/// ```
/// `match` 는 URL 에 대한 정규식이고, 이름 있는 그룹 `(?<이름>...)` 값을 `arguments` 의 `{이름}` 에 넣는다.
/// `{url}` 은 URL 전체로 치환된다.
struct DocumentRule: Decodable, Equatable {
    var match: String
    var server: String
    var tool: String
    var arguments: [String: String]?

    /// URL 이 규칙에 맞으면 도구 인자를 돌려준다.
    func arguments(for url: String) -> [String: String]? {
        guard let regex = try? NSRegularExpression(pattern: match),
              let m = regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) else { return nil }
        let groupNames = Self.groupNames(in: match)
        var result: [String: String] = [:]
        for (key, template) in arguments ?? [:] {
            var value = template.replacingOccurrences(of: "{url}", with: url)
            for name in groupNames {
                let r = m.range(withName: name)
                if r.location != NSNotFound, let range = Range(r, in: url) {
                    value = value.replacingOccurrences(of: "{\(name)}", with: String(url[range]))
                }
            }
            result[key] = value
        }
        return result
    }

    private static func groupNames(in pattern: String) -> [String] {
        let re = try! NSRegularExpression(pattern: #"\(\?<([A-Za-z][A-Za-z0-9]*)>"#)
        return re.matches(in: pattern, range: NSRange(pattern.startIndex..., in: pattern)).compactMap {
            Range($0.range(at: 1), in: pattern).map { String(pattern[$0]) }
        }
    }
}
