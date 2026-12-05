import Foundation

/// Dooray 웹 URL 에서 해석한 문서 참조.
enum DoorayReference: Equatable, CustomStringConvertible {
    case wikiPage(wikiId: String?, pageId: String)
    case task(projectId: String?, postId: String)

    /// 예)
    ///  https://{tenant}.dooray.com/wiki/{wikiId}/{pageId}
    ///  https://{tenant}.dooray.com/project/tasks/{postId}
    ///  https://{tenant}.dooray.com/project/posts/{postId}
    ///  https://{tenant}.dooray.com/project/{projectId}/{postId}
    static func parse(_ urlString: String) -> DoorayReference? {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.host?.contains("dooray") == true else { return nil }
        // 경로 + 프래그먼트(#/...) 모두에서 구성 요소를 모은다.
        var parts = url.pathComponents.filter { $0 != "/" }
        if let fragment = url.fragment {
            parts += fragment.split(separator: "/").map(String.init)
        }
        let numbers = parts.filter { !$0.isEmpty && $0.allSatisfy(\.isNumber) }

        if parts.contains("wiki") || parts.contains("pages") {
            switch numbers.count {
            case 0: return nil
            case 1: return .wikiPage(wikiId: nil, pageId: numbers[0])
            default: return .wikiPage(wikiId: numbers[numbers.count - 2], pageId: numbers[numbers.count - 1])
            }
        }
        if parts.contains("project") || parts.contains("task") || parts.contains("tasks") {
            switch numbers.count {
            case 0: return nil
            case 1: return .task(projectId: nil, postId: numbers[0])
            default: return .task(projectId: numbers[numbers.count - 2], postId: numbers[numbers.count - 1])
            }
        }
        return nil
    }

    var description: String {
        switch self {
        case .wikiPage(let w, let p): return "위키 페이지 (wikiId: \(w ?? "없음"), pageId: \(p))"
        case .task(let pr, let p): return "프로젝트 업무 (projectId: \(pr ?? "없음"), postId: \(p))"
        }
    }
}

/// Dooray 에서 가져온 문서.
struct DoorayDocument {
    var title: String
    var markdown: String
    /// 실제로 성공한 API 경로 (확인용)
    var endpoint: String
}

/// Dooray REST API 클라이언트 (Authorization: dooray-api {token}).
struct DoorayClient {
    static let tokenName = "DOORAY_API_TOKEN"
    static let baseURLKey = "doorayAPIBase"
    static let defaultBaseURL = "https://api.dooray.com"

    var baseURL: String
    var token: String
    /// 시도한 요청 기록 (dooray-check 에서 출력)
    var onRequest: ((String, Int, String?) -> Void)?

    static func fromEnvironment() throws -> DoorayClient {
        guard let token = Secrets.lookup(tokenName) else { throw DoorayError.missingToken }
        let base = UserDefaults.standard.string(forKey: baseURLKey)
            ?? ProcessInfo.processInfo.environment["DOORAY_API_BASE"]
            ?? defaultBaseURL
        return DoorayClient(baseURL: base, token: token)
    }

    func fetch(_ ref: DoorayReference, sourceURL: String) async throws -> DoorayDocument {
        switch ref {
        case .wikiPage(let wikiId, let pageId):
            var paths: [String] = []
            if let wikiId { paths.append("/wiki/v1/wikis/\(wikiId)/pages/\(pageId)") }
            paths.append("/wiki/v1/pages/\(pageId)")
            let (page, path) = try await firstSuccess(paths)
            return DoorayDocument(title: Self.title(page), markdown: Self.wikiMarkdown(page, url: sourceURL), endpoint: path)

        case .task(let projectId, let postId):
            var paths: [String] = []
            if let projectId { paths.append("/project/v1/projects/\(projectId)/posts/\(postId)") }
            paths.append("/project/v1/projects/*/posts/\(postId)")
            paths.append("/project/v1/posts/\(postId)")
            let (post, path) = try await firstSuccess(paths)
            // 댓글은 실패해도 무시
            let pid = projectId ?? post["projectId"]?.stringValue ?? post["project"]?.objectValue?["id"]?.stringValue
            var comments: [JSONValue] = []
            if let pid, let logs = try? await get("/project/v1/projects/\(pid)/posts/\(postId)/logs?size=100") {
                comments = logs.arrayValue ?? []
            }
            return DoorayDocument(title: Self.title(post), markdown: Self.taskMarkdown(post, comments: comments, url: sourceURL), endpoint: path)
        }
    }

    // MARK: - HTTP

    private func firstSuccess(_ paths: [String]) async throws -> ([String: JSONValue], String) {
        var errors: [String] = []
        for path in paths {
            do {
                if let obj = try await get(path).objectValue { return (obj, path) }
                errors.append("\(path): 결과 형식이 예상과 다름")
            } catch {
                errors.append("\(path): \(error.localizedDescription)")
            }
        }
        throw DoorayError.allFailed(errors)
    }

    /// 응답의 `result` 를 돌려준다. `header.isSuccessful == false` 면 오류.
    func get(_ path: String) async throws -> JSONValue {
        guard let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path) else {
            throw DoorayError.invalidURL(path)
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("dooray-api \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONDecoder().decode(JSONValue.self, from: data)
        let header = json?.objectValue?["header"]?.objectValue
        let message = header?["resultMessage"]?.stringValue
        onRequest?(path, status, message)

        guard (200..<300).contains(status) else {
            throw DoorayError.http(status: status, message: message ?? String(decoding: data.prefix(200), as: UTF8.self))
        }
        if header?["isSuccessful"]?.boolValue == false {
            throw DoorayError.api(code: header?["resultCode"]?.intValue ?? -1, message: message ?? "")
        }
        return json?.objectValue?["result"] ?? .null
    }

    // MARK: - Markdown 변환

    private static func title(_ obj: [String: JSONValue]) -> String {
        let subject = obj["subject"]?.stringValue ?? obj["title"]?.stringValue ?? "(제목 없음)"
        if let number = obj["taskNumber"]?.stringValue { return "[\(number)] \(subject)" }
        return subject
    }

    private static func body(_ obj: [String: JSONValue]) -> String {
        let body = obj["body"]?.objectValue
        let content = body?["content"]?.stringValue ?? ""
        let mime = body?["mimeType"]?.stringValue ?? ""
        if mime.contains("html") { return "```html\n\(content)\n```" }
        return content
    }

    private static func memberNames(_ value: JSONValue?) -> String {
        let list = value?.arrayValue ?? (value.map { [$0] } ?? [])
        let names = list.compactMap { v -> String? in
            let o = v.objectValue
            return o?["member"]?.objectValue?["name"]?.stringValue
                ?? o?["group"]?.objectValue?["projectMemberGroupName"]?.stringValue
                ?? o?["emailUser"]?.objectValue?["name"]?.stringValue
                ?? o?["name"]?.stringValue
        }
        return names.isEmpty ? "-" : names.joined(separator: ", ")
    }

    private static func date(_ value: JSONValue?) -> String {
        guard let s = value?.stringValue else { return "-" }
        return String(s.prefix(16)).replacingOccurrences(of: "T", with: " ")
    }

    static func wikiMarkdown(_ page: [String: JSONValue], url: String) -> String {
        var md = "# \(title(page))\n\n"
        md += "- 종류: 위키 페이지\n- URL: \(url)\n"
        md += "- 작성자: \(memberNames(page["creator"]))\n"
        md += "- 작성일: \(date(page["createdAt"]))\n"
        if page["updatedAt"] != nil { md += "- 수정일: \(date(page["updatedAt"]))\n" }
        md += "\n---\n\n" + body(page) + "\n"
        return md
    }

    static func taskMarkdown(_ post: [String: JSONValue], comments: [JSONValue], url: String) -> String {
        let users = post["users"]?.objectValue
        var md = "# \(title(post))\n\n"
        md += "- 종류: 프로젝트 업무\n- URL: \(url)\n"
        if let project = post["project"]?.objectValue?["code"]?.stringValue { md += "- 프로젝트: \(project)\n" }
        md += "- 상태: \(post["workflow"]?.objectValue?["name"]?.stringValue ?? post["workflowClass"]?.stringValue ?? "-")\n"
        md += "- 작성자: \(memberNames(users?["from"]))\n"
        md += "- 담당자: \(memberNames(users?["to"]))\n"
        if let cc = users?["cc"], !(cc.arrayValue ?? []).isEmpty { md += "- 참조자: \(memberNames(cc))\n" }
        if let due = post["dueDate"], due != .null { md += "- 기한: \(date(due))\n" }
        if let milestone = post["milestone"]?.objectValue?["name"]?.stringValue { md += "- 마일스톤: \(milestone)\n" }
        let tags = (post["tags"]?.arrayValue ?? []).compactMap { $0.objectValue?["name"]?.stringValue }
        if !tags.isEmpty { md += "- 태그: \(tags.joined(separator: ", "))\n" }
        md += "- 작성일: \(date(post["createdAt"]))\n"
        md += "\n---\n\n" + body(post) + "\n"

        let commentTexts = comments.compactMap { c -> String? in
            let o = c.objectValue
            let text = o?["body"]?.objectValue?["content"]?.stringValue ?? ""
            guard !text.isEmpty else { return nil }
            return "### \(memberNames(o?["creator"])) · \(date(o?["createdAt"]))\n\n\(text)"
        }
        if !commentTexts.isEmpty {
            md += "\n---\n\n## 댓글 (\(commentTexts.count))\n\n" + commentTexts.joined(separator: "\n\n") + "\n"
        }
        return md
    }
}

enum DoorayError: LocalizedError {
    case missingToken
    case invalidURL(String)
    case http(status: Int, message: String)
    case api(code: Int, message: String)
    case allFailed([String])

    var errorDescription: String? {
        switch self {
        case .missingToken: return "Dooray API 토큰이 없습니다. 설정(⌘,)에서 입력하세요."
        case .invalidURL(let p): return "잘못된 경로: \(p)"
        case .http(let status, let message):
            switch status {
            case 401: return "인증 실패 (401) — 토큰을 확인하세요. \(message)"
            case 403: return "권한 없음 (403) — 이 문서에 접근 권한이 없습니다. \(message)"
            case 404: return "찾을 수 없음 (404). \(message)"
            default: return "HTTP \(status): \(message)"
            }
        case .api(let code, let message): return "Dooray 오류 (\(code)): \(message)"
        case .allFailed(let errors): return "Dooray 문서를 가져오지 못했습니다.\n" + errors.map { "• " + $0 }.joined(separator: "\n")
        }
    }
}
