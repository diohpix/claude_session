import Foundation

/// 프로젝트 = 로컬 디렉터리 하나.
///
/// ```
/// <루트>/<프로젝트명>/
///   project.json            ← 문서 목록, 상태, 대화 기록
///   <문서 폴더>/원문.md      ← MCP 도구가 돌려준 원본
///   <문서 폴더>/분석.md      ← Claude 분석 결과
///   <문서 폴더>/대화.md      ← 추가 질문이 있으면 전체 대화
/// ```
struct Project: Codable, Identifiable {
    var id = UUID()
    var name: String
    var createdAt = Date()
    var documents: [DocumentItem] = []
    /// 소스코드 작업 디렉터리 (절대 경로). 예전 project.json 호환을 위해 Optional.
    var workDirectoryPaths: [String]?
    /// "작업 시작"으로 띄운 claude 세션들
    var workSessions: [WorkSession]?
    /// "계획 생성"으로 만든 계획 세션들 (최근 것이 앞)
    var planSessions: [PlanSession]?
    /// 자동 진행: 문서를 추가하면 분석 → 계획 → 작업 시작 → 완료 후 종료까지 이어서 진행
    var autoRun: Bool?
    /// 리뷰까지 끝나 보관한 작업 (최근 것이 앞). 목록에서 빠지고 "지난 문서"에서 본다.
    var archive: [ArchivedWork]?

    var workDirectories: [URL] {
        (workDirectoryPaths ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// 저장하지 않음 (불러올 때 디렉터리 위치로 채움)
    var directory: URL = URL(fileURLWithPath: "/")

    enum CodingKeys: String, CodingKey { case id, name, createdAt, documents, workDirectoryPaths, workSessions, planSessions, autoRun, archive }

    static let fileName = "project.json"
}

struct DocumentItem: Codable, Identifiable {
    enum Status: String, Codable {
        case fetching, analyzing, done, failed
    }

    var id = UUID()
    var url: String
    var title: String
    var folderName: String
    var status: Status = .fetching
    var errorMessage: String?
    var createdAt = Date()
    var updatedAt = Date()
    var conversation = Conversation()
    /// 갱신 확인에서 원문이 바뀐 것을 발견한 시각 (다시 분석하면 nil)
    var changedAt: Date?
    /// 예) "+12줄 / -3줄"
    var changeSummary: String?
    var lastCheckedAt: Date?

    /// URL 없이 직접 작성한 문서 (원문.md 를 앱에서 편집)
    var isWritten: Bool { url.isEmpty }
    /// 프롬프트·기록에 쓸 출처 (URL 또는 '직접 작성')
    var sourceLabel: String { isWritten ? "직접 작성" : url }

    static let sourceFile = "원문.md"
    static let previousSourceFile = "원문.이전.md"
    static let analysisFile = "분석.md"
    static let conversationFile = "대화.md"

    var preview: String {
        if let errorMessage, status == .failed { return errorMessage }
        let analysis = conversation.messages.first { $0.role == .assistant }?.text ?? ""
        return analysis
            .replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: "*", with: "")
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { $0.hasPrefix("- ") || $0.hasPrefix("> ") ? String($0.dropFirst(2)) : $0 }
            .filter { !$0.isEmpty && $0 != "---" }
            .prefix(2)
            .joined(separator: " ")
    }

    var servers: [String] {
        var seen = Set<String>()
        return conversation.messages.flatMap(\.toolCalls).map(\.server).filter { seen.insert($0).inserted }
    }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return title.localizedCaseInsensitiveContains(query)
            || url.localizedCaseInsensitiveContains(query)
            || conversation.messages.contains { $0.text.localizedCaseInsensitiveContains(query) }
    }
}

/// "작업 시작"으로 띄운 claude 세션 기록. 실행 상태는 ~/.claude/sessions 에서 읽는다.
struct WorkSession: Codable, Identifiable, Hashable {
    /// claude --session-id 로 넘긴 세션 ID
    var id: String
    var title: String
    var workDirectory: String
    var documentIDs: [UUID]
    var startedAt = Date()
    /// 작업지시.md / 작업시작.command 가 있는 폴더
    var runFolder: String
    /// 계획 세션에서 시작했으면 그 계획
    var planID: UUID?
    /// claude 가 완료 신호(curl /done/<세션 ID>)를 보낸 시각과 요약
    var completedAt: Date?
    var completionSummary: String?
    /// 작업 시작 시점의 HEAD (변경된 파일·리뷰 기준). git 저장소가 아니면 nil
    var baseRef: String?
    /// 적대적 코드 리뷰 기록 (라운드 순)
    var reviews: [ReviewRound]?
    /// 사용자가 커밋한 커밋 해시
    var commitRef: String?
    /// 그 커밋을 푸시한 시각 (다시 커밋하면 nil)
    var pushedAt: Date?
    /// 계획이 바뀌어 회차를 새로 시작하기 전의 리뷰 기록
    var reviewHistory: [ReviewRound]?

    var lastReview: ReviewRound? { reviews?.last }

    /// 결과 단계의 상태
    enum Outcome {
        /// 아직 완료 신호 전
        case working
        /// 리뷰 중이거나 지적을 반영하는 중
        case reviewing
        /// 완료 신호 없이 멈춰 터미널에서 사용자의 답을 기다림 (질문, 권한 확인)
        case awaitingReply
        /// 리뷰가 실패했거나 최대 회차 뒤에도 지적이 남음
        case needsAttention
        /// 끝남, 커밋 전
        case readyToCommit
        case committed
        case pushed

        var label: String {
            switch self {
            case .working: return "작업 중"
            case .reviewing: return "리뷰 중"
            case .awaitingReply: return "답을 기다림"
            case .needsAttention: return "확인 필요"
            case .readyToCommit: return "커밋 대기"
            case .committed: return "커밋됨"
            case .pushed: return "푸시됨"
            }
        }

        var icon: String {
            switch self {
            case .working: return "hammer"
            case .reviewing: return "magnifyingglass"
            case .awaitingReply: return "bubble.left.and.exclamationmark.bubble.right"
            case .needsAttention: return "exclamationmark.triangle.fill"
            case .readyToCommit: return "tray.and.arrow.up"
            case .committed: return "checkmark.circle.fill"
            case .pushed: return "arrow.up.circle.fill"
            }
        }
    }

    /// - reviewing: 리뷰 루프가 지금 이 세션을 리뷰하고 있는지 (ProjectStore.isReviewing)
    /// - awaitingReply: 터미널에서 사용자의 답을 기다리는지 (ClaudeSessionMonitor.awaitingReply)
    func outcome(reviewing: Bool, awaitingReply: Bool = false) -> Outcome {
        if pushedAt != nil { return .pushed }
        if commitRef != nil { return .committed }
        if reviewing { return .reviewing }
        if awaitingReply { return .awaitingReply }
        if let last = lastReview {
            switch last.verdict {
            case .running: return .reviewing
            case .pass: return .readyToCommit
            case .failed: return .needsAttention
            // 지적을 받고 다시 고치는 중이면 완료 신호가 지워져 있다
            case .fix: return last.round >= ReviewRound.maxRounds ? .needsAttention : completedAt == nil ? .reviewing : .readyToCommit
            }
        }
        return completedAt == nil ? .working : .readyToCommit
    }
}

/// 리뷰 한 번. 지적 사항이 있으면(FIX) 같은 세션을 --resume 으로 다시 열어 고치게 한다.
struct ReviewRound: Codable, Hashable {
    enum Verdict: String, Codable { case running, pass, fix, failed }

    var round: Int
    var startedAt = Date()
    var verdict: Verdict = .running
    /// 리뷰 결과 (마크다운)
    var text: String = ""
    /// 리뷰_<n>.md 경로
    var file: String?
    var error: String?

    static let maxRounds = 5
}

/// "계획 생성"으로 만든 계획 세션.
/// 선택한 문서들의 원문·분석을 Claude 가 종합해 작업 계획을 만들고, 이어서 질문으로 다듬는다.
///
/// ```
/// <프로젝트>/계획/<날짜_시각>/계획.md   ← 현재 계획 (작업 시작 때 사용)
/// <프로젝트>/계획/<날짜_시각>/대화.md   ← 계획 세션 전체 대화
/// ```
struct PlanSession: Codable, Identifiable {
    enum Status: String, Codable { case running, done, failed }

    var id = UUID()
    var title: String
    var documentIDs: [UUID]
    /// 사용자가 덧붙인 요청 사항
    var request: String = ""
    /// 계획을 세울 때 읽은 소스코드 디렉터리 (작업 시작 때 기본 선택)
    var workDirectories: [String]?
    /// 자동 진행으로 만든 계획이면 계획이 나오자마자 작업 세션을 시작한다
    var autoStartWork: Bool?
    /// 프로젝트 폴더 기준 상대 경로 (예: 계획/2026-12-04_103000)
    var folderName: String
    var status: Status = .running
    var errorMessage: String?
    var createdAt = Date()
    var updatedAt = Date()
    var conversation = Conversation()
    /// 계획.md 에 저장된 내용
    var plan: String?

    static let directoryName = "계획"
    static let planFile = "계획.md"
    static let conversationFile = "대화.md"
}

/// 보관한 작업 한 건: 작업 세션과 그 계획, 그때 쓴 문서의 사본.
/// 파일(문서 폴더·계획/·작업기록/)은 옮기지 않으므로 원문·리뷰 파일은 그 자리에서 읽는다.
struct ArchivedWork: Codable, Identifiable {
    var id = UUID()
    var archivedAt = Date()
    var session: WorkSession
    var plan: PlanSession?
    var documents: [DocumentItem]

    var title: String { session.title }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return session.title.localizedCaseInsensitiveContains(query)
            || (plan?.title.localizedCaseInsensitiveContains(query) ?? false)
            || documents.contains { $0.matches(query) }
    }
}
