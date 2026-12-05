import Foundation

/// 요금제 한도 사용률 (5시간 · 주간) 을 주기적으로 가져온다. Claude 와 Codex 가 각각 하나씩.
///
/// Claude: Claude Code 가 Keychain 에 저장한 로그인 정보("Claude Code-credentials")의 access token 으로
/// Anthropic 사용량 API(`/api/oauth/usage`)를 부른다. 공식 문서에 없는 API 라 바뀌면 동작하지 않을 수 있다.
/// - 토큰은 메모리에서만 쓰고 화면·로그에 남기지 않는다.
/// - 토큰이 만료돼도 직접 갱신하지 않는다 (갱신하면 Claude Code 의 로그인이 깨질 수 있음) → Claude Code 를 한 번 실행하면 다시 된다.
@MainActor
final class UsageMonitor: ObservableObject {
    typealias Fetch = @Sendable () async -> (Login, Result<[Limit], Failure>)
    private let fetch: Fetch
    /// 쓰는 모델 이름 (설정 파일에서 읽음, 없으면 nil = 기본 모델)
    private let readModel: @Sendable () -> String?
    init(fetch: @escaping Fetch, model: @escaping @Sendable () -> String?) {
        self.fetch = fetch
        self.readModel = model
    }

    static func claude() -> UsageMonitor { UsageMonitor(fetch: { await fetchClaude() }, model: { claudeModel() }) }

    /// 쓰는 모델: MyDog 설정 → ~/.claude/settings.json 의 model.
    /// 별칭(opus, sonnet …)이거나 설정이 없으면 최근 Claude Code 대화 기록에서 실제 모델 ID 를 찾아 "Opus 5.5" 처럼 보여 준다.
    nonisolated static func claudeModel() -> String? {
        var configured = UserDefaults.standard.string(forKey: ClaudeCLI.modelKey).flatMap { $0.isEmpty ? nil : $0 }
        if configured == nil {
            let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
            if let data = try? Data(contentsOf: file),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let m = json["model"] as? String, !m.isEmpty { configured = m }
        }
        if let configured, configured.hasPrefix("claude-") { return prettyClaudeModel(configured) }
        // 별칭이면 그 계열의 최근 모델, 설정이 없으면 최근 모델
        let alias = configured?.lowercased().replacingOccurrences(of: "[1m]", with: "")
        if let recent = recentClaudeModel(matching: alias) { return prettyClaudeModel(recent) }
        return configured
    }

    /// claude-opus-5-5 → Opus 5.5, claude-sonnet-4-5-20250929 → Sonnet 4.5
    nonisolated static func prettyClaudeModel(_ id: String) -> String {
        var parts = id.replacingOccurrences(of: "[1m]", with: "").split(separator: "-").map(String.init)
        if parts.first == "claude" { parts.removeFirst() }
        guard let family = parts.first else { return id }
        let version = parts.dropFirst().filter { $0.count <= 2 && Int($0) != nil }
        let name = family.prefix(1).uppercased() + family.dropFirst()
        return version.isEmpty ? name : "\(name) \(version.joined(separator: "."))"
    }

    /// 가장 최근에 바뀐 Claude Code 대화 기록(~/.claude/projects/*/*.jsonl)의 끝부분에서 마지막 모델 ID
    nonisolated private static func recentClaudeModel(matching alias: String?) -> String? {
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        var files: [(URL, Date)] = []
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [] where f.pathExtension == "jsonl" {
                let date = (try? f.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
                files.append((f, date))
            }
        }
        let regex = try! NSRegularExpression(pattern: #""model":"(claude-[^"]+)""#)
        for (file, _) in files.sorted(by: { $0.1 > $1.1 }).prefix(5) {
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
            guard let data = try? handle.readToEnd() else { continue }
            let text = String(decoding: data, as: UTF8.self)
            let ids = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
                .compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
            if let id = ids.last(where: { alias == nil || $0.contains(alias!) }) { return id }
        }
        return nil
    }

    struct Limit: Identifiable, Equatable {
        var id: String { kind + (model ?? "") }
        var kind: String
        /// 표시 이름 (5시간, 주간, 주간 · Opus …)
        var label: String
        var percent: Double
        var resetsAt: Date?
        var model: String?
    }

    /// 로그인 상태
    enum Login: Equatable {
        case unknown
        /// 로그인 정보가 없음 (로그아웃)
        case loggedOut
        /// 토큰 만료 — 해당 CLI 를 실행하면 갱신됨
        case expired
        /// 로그인됨 (요금제 이름, 예: team / pro / max)
        case loggedIn(plan: String?)
    }

    @Published private(set) var login: Login = .unknown
    @Published private(set) var limits: [Limit] = []
    @Published private(set) var model: String?
    @Published private(set) var error: String?
    @Published private(set) var updatedAt: Date?
    @Published private(set) var loading = false

    private var timer: Timer?
    static let interval: TimeInterval = 5 * 60

    func start() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        model = readModel()
        Task {
            let fetch = self.fetch
            let (login, result) = await Task.detached { await fetch() }.value
            loading = false
            updatedAt = Date()
            self.login = login
            switch result {
            case .success(let l): limits = l; error = nil
            case .failure(let e):
                error = e.message
                // 로그인이 안 돼 있으면 예전 사용률은 지운다 (다른 계정 값일 수 있음)
                if login == .loggedOut { limits = [] }
            }
        }
    }

    struct Failure: Error { var message: String }

    // MARK: - 가져오기

    nonisolated private static func fetchClaude() async -> (Login, Result<[Limit], Failure>) {
        guard let token = accessToken() else {
            return (.loggedOut, .failure(Failure(message: "터미널에서 claude 를 실행해 /login 으로 로그인하세요")))
        }
        let expiredMessage = "로그인 토큰 만료 — Claude Code 를 한 번 실행하면 갱신됩니다"
        if let exp = token.expiresAt, exp < Date() {
            return (.expired, .failure(Failure(message: expiredMessage)))
        }
        let loggedIn = Login.loggedIn(plan: token.plan)
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!, timeoutInterval: 15)
        req.setValue("Bearer \(token.value)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("MyDog", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                if status == 401 { return (.expired, .failure(Failure(message: expiredMessage))) }
                return (loggedIn, .failure(Failure(message: "사용량을 가져오지 못했습니다 (HTTP \(status))")))
            }
            let limits = parse(data)
            return (loggedIn, limits.isEmpty ? .failure(Failure(message: "사용량 정보가 없습니다")) : .success(limits))
        } catch {
            return (loggedIn, .failure(Failure(message: "사용량을 가져오지 못했습니다: \(error.localizedDescription)")))
        }
    }

    /// `limits` 배열이 있으면 그것을, 없으면 five_hour / seven_day 를 쓴다.
    nonisolated static func parse(_ data: Data) -> [Limit] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var result: [Limit] = []
        if let items = root["limits"] as? [[String: Any]] {
            for item in items {
                guard let kind = item["kind"] as? String else { continue }
                let percent = (item["percent_precise"] as? Double) ?? (item["percent"] as? Double) ?? 0
                let model = ((item["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
                let group = item["group"] as? String
                var label = group == "session" ? "5시간" : group == "weekly" ? "주간" : kind
                if let model { label += " · \(model)" }
                result.append(Limit(kind: kind, label: label, percent: percent,
                                    resetsAt: date(item["resets_at"]), model: model))
            }
        }
        if result.isEmpty {
            for (key, label) in [("five_hour", "5시간"), ("seven_day", "주간"),
                                 ("seven_day_opus", "주간 · Opus"), ("seven_day_sonnet", "주간 · Sonnet")] {
                guard let item = root[key] as? [String: Any] else { continue }
                let percent = (item["utilization_precise"] as? Double) ?? (item["utilization"] as? Double) ?? 0
                result.append(Limit(kind: key, label: label, percent: percent, resetsAt: date(item["resets_at"])))
            }
        }
        return result
    }

    nonisolated static func date(_ value: Any?) -> Date? {
        guard let s = value as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// Claude Code 가 저장한 OAuth access token. `security` 명령으로 읽는다 (그 항목의 접근 목록에 `security` 가 있어 묻지 않음).
    nonisolated private static func accessToken() -> (value: String, expiresAt: Date?, plan: String?)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        let exp = (oauth["expiresAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        return (token, exp, oauth["subscriptionType"] as? String)
    }
}

/// 사이드바에 보여 줄 사용량들 (환경 객체로 한 번에 넘긴다)
@MainActor
final class UsageMonitors: ObservableObject {
    let claude = UsageMonitor.claude()
    let codex = UsageMonitor.codex()

    func start() {
        claude.start()
        codex.start()
    }
}
