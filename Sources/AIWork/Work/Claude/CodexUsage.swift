import Foundation

/// Codex(ChatGPT 로그인) 요금제 한도 사용률.
///
/// Codex CLI 가 저장한 `~/.codex/auth.json` 의 access token 으로 ChatGPT 의 Codex 사용량 API
/// (`chatgpt.com/backend-api/wham/usage`)를 부른다. 공식 문서에 없는 API 라 바뀌면 동작하지 않을 수 있다.
/// - 토큰은 메모리에서만 쓰고 화면·로그에 남기지 않는다.
/// - 만료돼도 직접 갱신하지 않는다 (Codex 의 로그인이 깨지지 않도록) → codex 를 한 번 실행하면 다시 된다.
extension UsageMonitor {
    static func codex() -> UsageMonitor { UsageMonitor(fetch: { await fetchCodex() }, model: { codexModel() }) }

    /// ~/.codex/config.toml 맨 위(섹션 앞)의 model = "…"
    nonisolated static func codexModel() -> String? {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }
            guard line.hasPrefix("model"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard key == "model" else { continue }
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            return value.isEmpty ? nil : value
        }
        return nil
    }

    nonisolated private static func fetchCodex() async -> (Login, Result<[Limit], Failure>) {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String, !token.isEmpty else {
            return (.loggedOut, .failure(Failure(message: "터미널에서 codex login 으로 ChatGPT 계정에 로그인하세요")))
        }
        let expiredMessage = "로그인 토큰 만료 — codex 를 한 번 실행하면 갱신됩니다"
        if let exp = jwtExpiry(token), exp < Date() {
            return (.expired, .failure(Failure(message: expiredMessage)))
        }

        var req = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!, timeoutInterval: 15)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let account = tokens["account_id"] as? String, !account.isEmpty {
            req.setValue(account, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        req.setValue("codex_cli_rs", forHTTPHeaderField: "User-Agent")
        do {
            let (body, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 || status == 403 { return (.expired, .failure(Failure(message: expiredMessage))) }
            guard status == 200,
                  let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                return (.loggedIn(plan: nil), .failure(Failure(message: "사용량을 가져오지 못했습니다 (HTTP \(status))")))
            }
            let login = Login.loggedIn(plan: json["plan_type"] as? String)
            let limits = parseCodex(json)
            if limits.isEmpty { return (login, .failure(Failure(message: "사용량 정보가 없습니다"))) }
            return (login, .success(limits))
        } catch {
            return (.loggedIn(plan: nil), .failure(Failure(message: "사용량을 가져오지 못했습니다: \(error.localizedDescription)")))
        }
    }

    nonisolated static func parseCodex(_ json: [String: Any]) -> [Limit] {
        guard let rate = json["rate_limit"] as? [String: Any] else { return [] }
        var result: [Limit] = []
        for key in ["primary_window", "secondary_window"] {
            guard let w = rate[key] as? [String: Any] else { continue }
            let percent = (w["used_percent"] as? Double) ?? 0
            let seconds = (w["limit_window_seconds"] as? Double) ?? 0
            let reset = (w["reset_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
            result.append(Limit(kind: key, label: windowLabel(seconds), percent: percent, resetsAt: reset))
        }
        return result
    }

    /// 18000 → 5시간, 604800 → 주간
    nonisolated private static func windowLabel(_ seconds: Double) -> String {
        let hours = Int((seconds / 3600).rounded())
        if hours == 0 { return "한도" }
        if hours < 24 { return "\(hours)시간" }
        let days = hours / 24
        return days == 7 ? "주간" : "\(days)일"
    }

    /// JWT payload 의 exp (서명 검증 없이 만료 시각만 본다)
    nonisolated private static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = payload["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}
