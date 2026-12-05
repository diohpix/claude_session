import AppKit
import Foundation
import MCP

/// 프로젝트(로컬 디렉터리)와 문서 처리(MCP 로 가져오기 → Claude 분석)를 관리한다.
@MainActor
final class ProjectStore: ObservableObject {
    static let rootKey = "projectsRoot"

    @Published private(set) var projects: [Project] = []
    @Published private(set) var loadError: String?
    /// 처리 중인 문서의 현재 단계 ("dooray › get_page 호출 중…" 등)
    @Published private(set) var progress: [UUID: String] = [:]

    private var tasks: [UUID: Task<Void, Never>] = [:]

    var rootPath: String {
        get { UserDefaults.standard.string(forKey: Self.rootKey) ?? Self.defaultRoot }
        set { UserDefaults.standard.set(newValue, forKey: Self.rootKey); reload() }
    }

    static var defaultRoot: String {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AI Work").path
    }

    private var rootURL: URL { URL(fileURLWithPath: (rootPath as NSString).expandingTildeInPath, isDirectory: true) }

    init() { reload() }

    func project(_ id: UUID?) -> Project? { projects.first { $0.id == id } }

    func isRunning(_ docID: UUID) -> Bool { tasks[docID] != nil }

    // MARK: - 프로젝트

    func reload() {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
            let dirs = try fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey])
            let decoder = Self.decoder
            projects = dirs.compactMap { dir in
                let file = dir.appendingPathComponent(Project.fileName)
                guard let data = try? Data(contentsOf: file),
                      var project = try? decoder.decode(Project.self, from: data) else { return nil }
                project.directory = dir
                // 앱이 종료되며 중단된 작업은 실패로 표시
                for i in project.documents.indices where [.fetching, .analyzing].contains(project.documents[i].status)
                    && tasks[project.documents[i].id] == nil {
                    project.documents[i].status = .failed
                    project.documents[i].errorMessage = "처리가 중단됐습니다. 다시 시도하세요."
                }
                if var plans = project.planSessions {
                    for i in plans.indices where plans[i].status == .running && tasks[plans[i].id] == nil {
                        plans[i].status = .failed
                        plans[i].errorMessage = "계획 작성이 중단됐습니다. 다시 시도하세요."
                    }
                    // 프로젝트당 계획은 하나 — 예전 데이터에 여러 개면 가장 최근 것만 남긴다 (파일은 그대로)
                    project.planSessions = plans.max { $0.createdAt < $1.createdAt }.map { [$0] }
                }
                return project
            }
            .sorted { $0.createdAt < $1.createdAt }
            loadError = nil
        } catch {
            loadError = "프로젝트 폴더를 읽지 못했습니다 (\(rootPath)): \(error.localizedDescription)"
        }
    }

    /// 새 프로젝트 디렉터리를 만든다.
    func createProject(name: String) throws -> UUID {
        let clean = Self.sanitize(name.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !clean.isEmpty else { throw StoreError.message("프로젝트 이름을 입력하세요.") }
        let dir = rootURL.appendingPathComponent(clean, isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.path) {
            throw StoreError.message("같은 이름의 폴더가 이미 있습니다: \(dir.path)")
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var project = Project(name: name.trimmingCharacters(in: .whitespacesAndNewlines))
        project.directory = dir
        projects.append(project)
        save(project.id)
        return project.id
    }

    /// 프로젝트를 삭제한다: 목록에서 빼고 프로젝트 폴더(문서·계획·작업기록)를 휴지통으로 옮긴다.
    /// 작업 디렉터리(소스코드)는 건드리지 않는다. 진행 중인 처리가 있으면 거절한다.
    func deleteProject(_ projectID: UUID) throws {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else { return }
        let project = projects[p]
        if project.documents.contains(where: { isRunning($0.id) || isChecking($0.id) })
            || (project.planSessions ?? []).contains(where: { isRunning($0.id) })
            || autoBatches[projectID] != nil {
            throw StoreError.message("가져오기·분석 중인 문서나 작성 중인 계획이 있어 삭제할 수 없습니다. 끝나거나 취소한 뒤 다시 시도하세요.")
        }
        if let busy = busyWorkSession(in: project) {
            throw StoreError.message("작업 세션 '\(busy.title)' 이 진행 중이라 삭제할 수 없습니다. 작업이 끝나거나 종료한 뒤 다시 시도하세요.")
        }
        // 프로젝트 루트 안의 폴더만 휴지통으로 (다른 곳을 지우지 않도록)
        let dir = project.directory.standardizedFileURL
        let root = rootURL.standardizedFileURL.path + "/"
        if dir.path.hasPrefix(root), FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
        }
        projects.remove(at: p)
        pendingPlanRegen[projectID] = nil
    }

    /// 프로젝트 이름을 바꾼다. `renameFolder` 면 디렉터리 이름도 같이 바꾸고 기록된 경로를 고친다.
    func renameProject(_ projectID: UUID, to newName: String, renameFolder: Bool) throws {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else { return }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw StoreError.message("프로젝트 이름을 입력하세요.") }

        if renameFolder {
            let old = projects[p].directory
            let clean = Self.sanitize(name)
            guard !clean.isEmpty else { throw StoreError.message("폴더 이름으로 쓸 수 없는 이름입니다.") }
            let new = old.deletingLastPathComponent().appendingPathComponent(clean, isDirectory: true)
            if new.standardizedFileURL.path != old.standardizedFileURL.path {
                if projects[p].documents.contains(where: { isRunning($0.id) })
                    || (projects[p].planSessions ?? []).contains(where: { isRunning($0.id) }) {
                    throw StoreError.message("가져오기·분석 중인 문서나 계획 세션이 있어 폴더 이름을 바꿀 수 없습니다. 끝난 뒤 다시 시도하세요.")
                }
                // 대소문자만 다른 경우(APFS 기본)는 같은 폴더로 보고 그대로 옮긴다.
                if FileManager.default.fileExists(atPath: new.path),
                   new.path.lowercased() != old.path.lowercased() {
                    throw StoreError.message("같은 이름의 폴더가 이미 있습니다: \(new.path)")
                }
                try FileManager.default.moveItem(at: old, to: new)
                projects[p].directory = new
                // 작업 기록 폴더 경로도 새 위치로
                let oldPrefix = old.standardizedFileURL.path, newPrefix = new.standardizedFileURL.path
                if var sessions = projects[p].workSessions {
                    for i in sessions.indices where sessions[i].runFolder.hasPrefix(oldPrefix) {
                        sessions[i].runFolder = newPrefix + sessions[i].runFolder.dropFirst(oldPrefix.count)
                    }
                    projects[p].workSessions = sessions
                }
            }
        }
        projects[p].name = name
        save(projectID)
    }

    // MARK: - 갱신 확인

    @Published private(set) var checkingProjects: Set<UUID> = []
    /// 변경 확인 중인 문서
    @Published private(set) var checkingDocs: Set<UUID> = []

    func isChecking(_ docID: UUID) -> Bool { checkingDocs.contains(docID) }

    /// 문서 하나를 Dooray 에서 다시 받아 변경을 확인한다.
    /// 바뀌었고 그 문서가 계획 세션에 쓰였으면 → 다시 분석 → 계획 재생성
    func checkUpdate(_ docID: UUID, in projectID: UUID, hub: MCPHub) async -> CheckReport {
        let report = await checkUpdates(projectID: projectID, only: [docID])
        if !report.changed.isEmpty { documentSourceChanged(docID, in: projectID, hub: hub) }
        return report
    }

    // MARK: - 문서가 바뀌면 계획 재생성

    /// 원문이 바뀌어 계획을 다시 만들 문서 (프로젝트 → 문서). 문서 분석이 끝나면 처리한다.
    private var pendingPlanRegen: [UUID: Set<UUID>] = [:]

    private func plans(using docID: UUID, in projectID: UUID) -> [PlanSession] {
        (project(projectID)?.planSessions ?? []).filter { $0.documentIDs.contains(docID) }
    }

    /// 원문이 바뀐 문서가 계획에 쓰였으면: 문서를 다시 분석하고, 끝나면 그 계획들을 새로 만든다.
    private func documentSourceChanged(_ docID: UUID, in projectID: UUID, hub: MCPHub) {
        guard !plans(using: docID, in: projectID).isEmpty else { return }
        pendingPlanRegen[projectID, default: []].insert(docID)
        if !isRunning(docID) { reanalyze(docID, in: projectID, hub: hub) }
    }

    /// 대기 중인 문서의 분석이 모두 끝났으면 → 그 문서를 쓴 계획 세션을 지우고 같은 설정으로 다시 만든다.
    private func regeneratePlansIfReady(hub: MCPHub) {
        for (projectID, docIDs) in pendingPlanRegen {
            guard !docIDs.contains(where: { isRunning($0) }) else { continue }
            pendingPlanRegen[projectID] = nil
            guard let project = project(projectID),
                  let old = project.planSessions?.first,
                  !Set(old.documentIDs).isDisjoint(with: docIDs) else { continue }
            let docs = old.documentIDs.filter { id in project.documents.contains { $0.id == id && $0.status == .done } }
            guard !docs.isEmpty else { continue }
            let dirs = (old.workDirectories ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            // 기존 계획과 작업 세션 목록을 비우고 새로 만든다. 작업이 있었으면 새 계획으로 작업도 새로 시작한다.
            let hadWork = !(project.workSessions ?? []).isEmpty
            do {
                try startPlan(documentIDs: docs, workDirectories: dirs, request: old.request,
                              in: projectID, hub: hub, autoStartWork: hadWork)
                Notifier.post(title: "문서가 바뀌어 계획을 다시 만듭니다",
                              body: old.title + (hadWork ? "\n새 계획이 나오면 작업 세션을 새로 시작합니다." : ""))
            } catch {
                Notifier.post(title: "계획 재생성 실패 — \(old.title)", body: error.localizedDescription)
            }
        }
    }

    struct CheckReport {
        var changed: [String] = []
        var unchanged = 0
        var failed: [String] = []
        var skipped = 0
    }

    /// 프로젝트의 Dooray 문서를 다시 받아 저장된 원문과 비교한다.
    /// 바뀐 문서는 원문을 새로 저장하고(이전 원문은 원문.이전.md) "변경됨"으로 표시한다.
    /// - only: 지정하면 그 문서만 확인
    func checkUpdates(projectID: UUID, only: Set<UUID>? = nil) async -> CheckReport {
        var report = CheckReport()
        guard let project = project(projectID), !checkingProjects.contains(projectID) else { return report }
        let targets = project.documents.filter { only?.contains($0.id) ?? true }
        guard !targets.contains(where: { checkingDocs.contains($0.id) }) else { return report }
        if only == nil { checkingProjects.insert(projectID) }
        checkingDocs.formUnion(targets.map(\.id))
        defer {
            checkingProjects.remove(projectID)
            checkingDocs.subtract(targets.map(\.id))
        }

        let client: DoorayClient
        do { client = try DoorayClient.fromEnvironment() } catch {
            report.failed.append(error.localizedDescription)
            return report
        }

        for doc in targets {
            guard let ref = DoorayReference.parse(doc.url), !isRunning(doc.id),
                  [.done, .failed].contains(doc.status) else { report.skipped += 1; continue }
            progress[doc.id] = "변경 확인 중…"
            defer { progress[doc.id] = nil }
            let folder = folderURL(of: doc, in: project)
            let sourceURL = folder.appendingPathComponent(DocumentItem.sourceFile)
            do {
                let fetched = try await client.fetch(ref, sourceURL: doc.url)
                let old = try? String(contentsOf: sourceURL, encoding: .utf8)
                if old == fetched.markdown {
                    report.unchanged += 1
                    update(projectID, doc.id) { d in d.lastCheckedAt = Date(); return d }
                    continue
                }
                if let old {
                    try? old.write(to: folder.appendingPathComponent(DocumentItem.previousSourceFile), atomically: true, encoding: .utf8)
                }
                write(fetched.markdown, to: folder, file: DocumentItem.sourceFile)
                let summary = old.map { Self.lineDiffSummary(old: $0, new: fetched.markdown) } ?? "원문 새로 저장"
                report.changed.append("\(fetched.title) (\(summary))")
                update(projectID, doc.id) { d in
                    d.title = String(fetched.title.prefix(100))
                    d.lastCheckedAt = Date()
                    // 원문이 처음 생긴 경우(이전에 가져오기 실패)는 분석이 필요하다는 뜻으로 표시
                    d.changedAt = Date()
                    d.changeSummary = summary
                    d.updatedAt = Date()
                    return d
                }
            } catch {
                report.failed.append("\(doc.title): \(error.localizedDescription)")
            }
        }
        return report
    }

    static func lineDiffSummary(old: String, new: String) -> String {
        let diff = new.components(separatedBy: "\n").difference(from: old.components(separatedBy: "\n"))
        return "+\(diff.insertions.count)줄 / -\(diff.removals.count)줄"
    }

    // MARK: - 작업 세션

    func addWorkSession(_ session: WorkSession, to projectID: UUID) {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else { return }
        var session = session
        // 변경된 파일·리뷰의 기준 커밋
        if session.baseRef == nil { session.baseRef = Git.head(URL(fileURLWithPath: session.workDirectory, isDirectory: true)) }
        projects[p].workSessions = [session] + (projects[p].workSessions ?? [])
        save(projectID)
    }

    /// 완료 신호를 기록한다. MyDog 이 띄운 세션이 아니면 false.
    func markWorkSessionCompleted(_ id: String, summary: String) -> Bool {
        for p in projects.indices {
            guard let i = projects[p].workSessions?.firstIndex(where: { $0.id == id }) else { continue }
            projects[p].workSessions![i].completedAt = Date()
            projects[p].workSessions![i].completionSummary = summary.isEmpty ? nil : summary
            save(projects[p].id)
            return true
        }
        return false
    }

    func workSession(_ id: String) -> WorkSession? {
        projects.lazy.compactMap { $0.workSessions?.first { $0.id == id } }.first
    }

    // MARK: - 적대적 코드 리뷰 루프

    nonisolated static let reviewLoopKey = "reviewLoopEnabled"
    /// 기본: 켬
    nonisolated static var reviewLoopEnabled: Bool {
        UserDefaults.standard.object(forKey: reviewLoopKey) as? Bool ?? true
    }

    /// 리뷰 중인 세션의 현재 단계
    @Published private(set) var reviewProgress: [String: String] = [:]
    private var reviewTasks: [String: Task<Void, Never>] = [:]

    func isReviewing(_ sessionID: String) -> Bool { reviewTasks[sessionID] != nil }

    /// 완료 신호 뒤 세션을 종료했으면 → 변경 사항을 리뷰하고, 지적이 있으면 같은 세션에 반영시킨다 (최대 5회).
    func reviewAfterDone(_ sessionID: String, hub: MCPHub) {
        guard Self.reviewLoopEnabled, reviewTasks[sessionID] == nil,
              let (projectID, session) = locateSession(sessionID), let base = session.baseRef,
              let project = project(projectID) else { return }
        let round = (session.reviews?.count ?? 0) + 1
        guard round <= ReviewRound.maxRounds else { return }
        let dir = URL(fileURLWithPath: session.workDirectory, isDirectory: true)
        let runFolder = URL(fileURLWithPath: session.runFolder, isDirectory: true)

        let diff: String
        do {
            guard !(try Git.changes(dir, base: base)).isEmpty else {
                appendReview(sessionID, ReviewRound(round: round, verdict: .pass, text: "변경된 파일이 없습니다."))
                announceResult(sessionID, title: "리뷰 생략 — \(session.title)", body: "변경된 파일이 없습니다.")
                return
            }
            diff = try Git.diffText(dir, base: base)
        } catch {
            appendReview(sessionID, ReviewRound(round: round, verdict: .failed, error: error.localizedDescription))
            return
        }

        appendReview(sessionID, ReviewRound(round: round))
        reviewProgress[sessionID] = "코드 리뷰 \(round)/\(ReviewRound.maxRounds) 중…"
        let prompt = reviewPrompt(session: session, project: project, diff: diff, round: round)
        reviewTasks[sessionID] = Task { [weak self] in
            let outcome = await ClaudeRunner.run(prompt: prompt, conversation: nil,
                                                 cwd: runFolder.appendingPathComponent("리뷰", isDirectory: true),
                                                 hub: hub, persist: false, useMCP: false,
                                                 readableDirectories: [dir, project.directory], stage: .review) { [weak self] in
                self?.reviewProgress[sessionID] = "코드 리뷰 \(round)/\(ReviewRound.maxRounds) — \($0)"
            }
            guard let self else { return }
            self.reviewTasks[sessionID] = nil
            self.reviewProgress[sessionID] = nil
            self.finishReview(sessionID, round: round, outcome: outcome.result, dir: dir, runFolder: runFolder,
                              projectDirectory: project.directory)
        }
    }

    func cancelReview(_ sessionID: String) { reviewTasks[sessionID]?.cancel() }

    private func finishReview(_ sessionID: String, round: Int, outcome: ConversationEngine.Outcome.Result,
                              dir: URL, runFolder: URL, projectDirectory: URL) {
        let title = workSession(sessionID)?.title ?? "작업 세션"
        switch outcome {
        case .failure(let message):
            updateReview(sessionID, round) { $0.verdict = .failed; $0.error = message }
            announceResult(sessionID, title: "리뷰 실패 — \(title)", body: message)
        case .success(let text):
            let verdict = Self.parseVerdict(text)
            let file = runFolder.appendingPathComponent("리뷰_\(round).md")
            try? "# 코드 리뷰 \(round)/\(ReviewRound.maxRounds) — \(verdict == .pass ? "통과" : "지적 있음")\n\n\(text)\n"
                .write(to: file, atomically: true, encoding: .utf8)
            updateReview(sessionID, round) { $0.verdict = verdict; $0.text = text; $0.file = file.path }

            if verdict == .pass {
                announceResult(sessionID, title: "리뷰 통과 — \(title)", body: "라운드 \(round). 결과를 보고 커밋·푸시 여부를 결정하세요.")
            } else if round >= ReviewRound.maxRounds {
                announceResult(sessionID, title: "리뷰 \(round)회 후에도 지적 남음 — \(title)",
                              body: "자동 반영을 멈췄습니다. 리뷰 내용을 확인하세요.")
            } else {
                // 같은 세션을 다시 열어 지적 사항을 반영시킨다
                let fixFile = runFolder.appendingPathComponent("리뷰반영_\(round).md")
                let fixPrompt = """
                코드 리뷰 (라운드 \(round)/\(ReviewRound.maxRounds)) 에서 아래 지적이 나왔다.
                - 타당한 지적은 고쳐라. 타당하지 않다고 판단하면 고치지 말고 이유를 짧게 적어라.
                - 고친 뒤 빌드·테스트가 있으면 실행해 확인해라.
                - 모두 끝나면 지시받은 대로 완료 신호를 보내라. 커밋·푸시는 하지 마라.

                <review>
                \(text)
                </review>
                """
                do {
                    try fixPrompt.write(to: fixFile, atomically: true, encoding: .utf8)
                    clearWorkSessionCompletion(sessionID)
                    try WorkLauncher.resume(sessionID: sessionID, workDirectory: dir, runFolder: runFolder,
                                            addDirectory: projectDirectory, promptFile: fixFile)
                    Notifier.post(title: "리뷰 지적 반영 중 — \(title)", body: "라운드 \(round)/\(ReviewRound.maxRounds)")
                } catch {
                    Notifier.post(title: "리뷰 반영 실패 — \(title)", body: error.localizedDescription)
                }
            }
        }
    }

    /// 마지막 쪽의 "VERDICT: PASS|FIX" (없으면 지적이 있는 것으로 본다)
    nonisolated static func parseVerdict(_ text: String) -> ReviewRound.Verdict {
        for line in text.split(separator: "\n").reversed() {
            let l = line.uppercased().replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "`", with: "")
            if l.contains("VERDICT:") || l.contains("VERDICT :") {
                return l.contains("PASS") ? .pass : .fix
            }
        }
        return .fix
    }

    private func reviewPrompt(session: WorkSession, project: Project, diff: String, round: Int) -> String {
        let promptFile = URL(fileURLWithPath: session.runFolder).appendingPathComponent(WorkLauncher.promptFile).path
        var text = """
        당신은 적대적인 코드 리뷰어입니다. 다른 AI 가 아래 작업 지시에 따라 코드를 고쳤습니다.
        변경이 틀렸다고 가정하고 문제를 찾으세요. 칭찬이나 요약은 쓰지 마세요.

        - 저장소: \(session.workDirectory) (Read · Grep · Glob 으로 주변 코드와 호출부를 확인할 수 있습니다)
        - 작업 지시(계획 포함): \(promptFile)
        - 리뷰 라운드: \(round)/\(ReviewRound.maxRounds)

        찾을 것: 요구 사항·계획 누락, 버그, 회귀(기존 동작 깨짐), 경계 조건, 에러 처리 누락, 동시성 문제, 보안 문제, 빠진 테스트.
        - 확실한 문제만 쓰세요. 근거는 `경로:줄` 과 재현 시나리오로 대세요. 추측이면 쓰지 마세요.
        - 스타일·취향·이름 짓기는 지적하지 마세요.

        형식:
        ## 지적 사항
        1. [높음|중간|낮음] 제목 — `경로:줄`
           문제: …  / 고치는 방법: …

        마지막 줄에는 반드시 다음 중 하나만 쓰세요.
        - 높음·중간 지적이 하나라도 있으면: VERDICT: FIX
        - 없으면(낮음만 있거나 지적 없음): VERDICT: PASS

        """
        if let previous = session.reviews?.last(where: { $0.verdict == .fix }), !previous.text.isEmpty {
            text += "\n이전 라운드의 지적 (이번 변경에서 제대로 고쳐졌는지도 확인하세요):\n<previous_review>\n\(previous.text)\n</previous_review>\n"
        }
        text += "\n작업 시작 시점(\(session.baseRef?.prefix(10) ?? "")) 대비 변경:\n<diff>\n\(diff)\n</diff>\n"
        return text
    }

    private func appendReview(_ sessionID: String, _ review: ReviewRound) {
        updateSession(sessionID) { $0.reviews = ($0.reviews ?? []) + [review] }
    }

    private func updateReview(_ sessionID: String, _ round: Int, _ change: (inout ReviewRound) -> Void) {
        updateSession(sessionID) { s in
            guard let i = s.reviews?.firstIndex(where: { $0.round == round }) else { return }
            change(&s.reviews![i])
        }
    }

    private func updateSession(_ sessionID: String, _ change: (inout WorkSession) -> Void) {
        for p in projects.indices {
            guard let i = projects[p].workSessions?.firstIndex(where: { $0.id == sessionID }) else { continue }
            change(&projects[p].workSessions![i])
            save(projects[p].id)
            return
        }
    }

    private func locateSession(_ sessionID: String) -> (UUID, WorkSession)? {
        for p in projects {
            if let s = p.workSessions?.first(where: { $0.id == sessionID }) { return (p.id, s) }
        }
        return nil
    }

    // MARK: - 커밋 · 푸시 (사용자가 결정)

    func commit(_ sessionID: String, message: String) throws -> String {
        guard let (_, s) = locateSession(sessionID) else { throw StoreError.message("세션을 찾지 못했습니다.") }
        let sha = try Git.commitAll(URL(fileURLWithPath: s.workDirectory, isDirectory: true), message: message)
        updateSession(sessionID) { $0.commitRef = sha; $0.pushedAt = nil }
        return sha
    }

    func push(_ sessionID: String) throws -> String {
        guard let (_, s) = locateSession(sessionID) else { throw StoreError.message("세션을 찾지 못했습니다.") }
        let out = try Git.push(URL(fileURLWithPath: s.workDirectory, isDirectory: true))
        updateSession(sessionID) { $0.pushedAt = Date() }
        return out
    }

    /// 작업 세션이 들어 있는 프로젝트
    func projectID(ofWorkSession id: String) -> UUID? { locateSession(id)?.0 }

    /// 리뷰가 끝나 결과를 볼 차례인 작업 세션. 화면이 그 세션의 결과 단계를 고르고 nil 로 돌려놓는다.
    @Published var resultRequest: String?

    /// 결과 단계를 보여 줄 때: 화면에 알리고, 누르면 결과로 가는 알림을 보낸다.
    private func announceResult(_ sessionID: String, title: String, body: String) {
        resultRequest = sessionID
        Notifier.post(title: title, body: body, workSession: sessionID)
    }

    /// 이어서 열 때 완료 표시를 지운다.
    func clearWorkSessionCompletion(_ id: String) {
        for p in projects.indices {
            guard let i = projects[p].workSessions?.firstIndex(where: { $0.id == id }),
                  projects[p].workSessions![i].completedAt != nil else { continue }
            projects[p].workSessions![i].completedAt = nil
            projects[p].workSessions![i].completionSummary = nil
            save(projects[p].id)
        }
    }

    /// 터미널에서 실행 중이거나 리뷰 중인 작업 세션 (있으면 새 계획을 만들지 않는다)
    func busyWorkSession(in project: Project) -> WorkSession? {
        (project.workSessions ?? []).first { ClaudeSessionMonitor.isLive($0.id) || isReviewing($0.id) }
    }

    /// 목록에서만 제거한다 (claude 세션 기록은 그대로).
    func removeWorkSession(_ id: String, from projectID: UUID) {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[p].workSessions?.removeAll { $0.id == id }
        save(projectID)
    }

    // MARK: - 계획 세션 (계획 생성)

    func planFolderURL(of plan: PlanSession, in project: Project) -> URL {
        project.directory.appendingPathComponent(plan.folderName, isDirectory: true)
    }

    /// 선택한 문서들로 계획 세션을 만들고 Claude 에게 작업 계획을 요청한다.
    @discardableResult
    func startPlan(documentIDs: [UUID], workDirectories: [URL], request: String,
                   in projectID: UUID, hub: MCPHub, autoStartWork: Bool = false) throws -> UUID {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else {
            throw StoreError.message("프로젝트를 찾을 수 없습니다.")
        }
        let project = projects[p]
        let docs = project.documents.filter { documentIDs.contains($0.id) }
        guard !docs.isEmpty else { throw StoreError.message("분석할 문서를 선택하세요.") }
        if let busy = busyWorkSession(in: project) {
            throw StoreError.message("작업 세션 '\(busy.title)' 이 진행 중이라 새 계획을 만들 수 없습니다. 작업이 끝나거나 종료한 뒤 다시 시도하세요.")
        }

        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        let folderName = PlanSession.directoryName + "/" + f.string(from: Date())
        let title = docs[0].title + (docs.count > 1 ? " 외 \(docs.count - 1)개" : "")
        var plan = PlanSession(title: title, documentIDs: docs.map(\.id),
                               request: request.trimmingCharacters(in: .whitespacesAndNewlines),
                               folderName: folderName)
        plan.workDirectories = workDirectories.map(\.path)
        if autoStartWork { plan.autoStartWork = true }
        var shown = "계획 생성 요청 — 문서 \(docs.count)개\n" + docs.map { "- \($0.title)" }.joined(separator: "\n")
        if !workDirectories.isEmpty {
            shown += "\n\n코드: " + workDirectories.map(\.lastPathComponent).joined(separator: ", ")
        }
        if !plan.request.isEmpty { shown += "\n\n요청 사항: \(plan.request)" }
        plan.conversation.messages.append(ChatMessage(role: .user, text: shown))

        // 프로젝트당 계획은 하나 — 기존 계획을 대체하고 작업 세션 목록도 비운다.
        // 파일(계획/·작업기록/)과 작업 디렉터리의 코드 변경은 그대로 둔다.
        for old in projects[p].planSessions ?? [] { cancel(old.id) }
        projects[p].planSessions = [plan]
        projects[p].workSessions = nil
        save(projectID)
        try? FileManager.default.createDirectory(at: planFolderURL(of: plan, in: project), withIntermediateDirectories: true)

        let codeDirs = ClaudeRunner.backend == .cli ? workDirectories : []
        let prompt = planPrompt(docs: docs, request: plan.request, codeDirectories: codeDirs, project: project)
        runPlan(plan.id, projectID: projectID, hub: hub, prompt: prompt, label: "\(AIStage.plan.provider.label) 가 문서를 종합해 계획을 세우는 중…")
        return plan.id
    }

    /// 계획 세션에서 이어서 질문한다 (계획 수정 요청 포함).
    func askPlan(_ question: String, plan planID: UUID, in projectID: UUID, hub: MCPHub) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, tasks[planID] == nil else { return }
        updatePlan(projectID, planID) { $0.conversation.messages.append(ChatMessage(role: .user, text: q)) }
        let prompt = q + """


        (계획을 바꾸는 요청이면 바뀐 부분만이 아니라 수정된 전체 계획을 처음 형식 그대로 다시 써 주세요. \
        질문에 답하는 것이면 계획을 다시 쓰지 말고 답만 해 주세요.)
        """
        runPlan(planID, projectID: projectID, hub: hub, prompt: prompt, label: "Claude 에게 질문하는 중…")
    }

    /// 계획 세션의 마지막 답변을 계획.md 로 저장한다.
    func adoptLastAnswerAsPlan(_ planID: UUID, in projectID: UUID) {
        guard let project = project(projectID),
              let plan = project.planSessions?.first(where: { $0.id == planID }),
              let text = plan.conversation.messages.last(where: { $0.role == .assistant })?.text else { return }
        savePlanFile(text, plan: plan, project: project)
        updatePlan(projectID, planID) { $0.plan = text }
    }

    func removePlan(_ planID: UUID, from projectID: UUID) {
        cancel(planID)
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[p].planSessions?.removeAll { $0.id == planID }
        save(projectID)
    }

    private func planPrompt(docs: [DocumentItem], request: String, codeDirectories: [URL], project: Project) -> String {
        var text = """
        다음은 하나의 업무와 관련된 Dooray 문서 \(docs.count)개입니다. 문서들을 종합해 개발 작업 계획을 세워 주세요.
        이 계획은 이후 소스코드 저장소에서 Claude Code 에게 작업 지시로 전달됩니다.

        """
        if codeDirectories.isEmpty {
            text += """
            다음 형식으로 작성하세요.
            # 작업 계획: <업무 이름>
            ## 1. 목표 (2~3줄)
            ## 2. 요구 사항 (문서 근거와 함께, 문서 제목을 괄호로 표시)
            ## 3. 작업 단계 (체크박스 목록. 단계마다 무엇을 하고 어떻게 확인하는지)
            ## 4. 완료 기준
            ## 5. 확인이 필요한 점 · 리스크 (문서끼리 충돌하거나 불분명한 부분)

            - 문서에 근거가 없는 내용은 추측해서 넣지 말고 "확인 필요"로 남기세요.
            - 소스코드는 보지 않았으므로, 코드 구조에 대한 내용은 가정임을 밝히세요.

            """
        } else {
            text += "소스코드 디렉터리 (Read · Grep · Glob 도구로 읽을 수 있습니다. 수정은 할 수 없습니다):\n"
            text += codeDirectories.map { "- \($0.path)" }.joined(separator: "\n") + "\n\n"
            text += """
            먼저 문서의 요구 사항과 관련된 코드를 찾아 읽고(진입점, 관련 화면·API·모델, 비슷한 기존 기능), 그 결과를 바탕으로 계획을 세우세요.

            다음 형식으로 작성하세요.
            # 작업 계획: <업무 이름>
            ## 1. 목표 (2~3줄)
            ## 2. 요구 사항 (문서 근거와 함께, 문서 제목을 괄호로 표시)
            ## 3. 현재 코드 파악 (관련 파일·타입·함수와 지금 동작. `경로:줄` 형식으로 근거 표시)
            ## 4. 작업 단계 (체크박스 목록. 단계마다 수정·추가할 파일, 무엇을 바꾸는지, 어떻게 확인하는지)
            ## 5. 완료 기준 (실행할 테스트·빌드 명령이 있으면 함께)
            ## 6. 확인이 필요한 점 · 리스크 (문서끼리 충돌, 문서와 코드가 다른 부분, 불분명한 부분)

            - 문서·코드에 근거가 없는 내용은 추측해서 넣지 말고 "확인 필요"로 남기세요.
            - 읽지 않은 코드에 대해 단정하지 마세요. 찾지 못한 부분은 찾지 못했다고 쓰세요.

            """
        }
        if !request.isEmpty { text += "\n사용자 요청 사항: \(request)\n" }
        for (i, doc) in docs.enumerated() {
            let source = sourceText(of: doc, in: project) ?? "(원문 없음)"
            text += "\n<document index=\"\(i + 1)\" title=\"\(doc.title)\" url=\"\(doc.sourceLabel)\">\n\(source)\n</document>\n"
            if let analysis = doc.conversation.messages.first(where: { $0.role == .assistant })?.text, !analysis.isEmpty {
                text += "<analysis index=\"\(i + 1)\">\n\(analysis)\n</analysis>\n"
            }
        }
        return text
    }

    private func runPlan(_ planID: UUID, projectID: UUID, hub: MCPHub, prompt: String, label: String) {
        guard tasks[planID] == nil,
              let project = project(projectID),
              let plan = project.planSessions?.first(where: { $0.id == planID }) else { return }
        let conversation = plan.conversation.canContinue ? plan.conversation : nil
        let isFirst = conversation == nil
        let cwd = planFolderURL(of: plan, in: project)
        // 이어서 질문할 때도 같은 폴더를 읽을 수 있어야 한다.
        let codeDirs = (plan.workDirectories ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        updatePlan(projectID, planID) { $0.status = .running; $0.errorMessage = nil }
        progress[planID] = label
        tasks[planID] = Task { [weak self] in
            let outcome = await ClaudeRunner.run(prompt: prompt, conversation: conversation, cwd: cwd,
                                                 hub: hub, persist: true, useMCP: false,
                                                 readableDirectories: codeDirs, stage: .plan) { [weak self] in
                self?.progress[planID] = $0
            }
            guard let self else { return }
            self.updatePlan(projectID, planID) { p in
                switch outcome.result {
                case .success(let text):
                    p.conversation.messages.append(ChatMessage(role: .assistant, text: text, toolCalls: outcome.toolCalls))
                    p.conversation.apiMessages = outcome.apiMessages
                    p.conversation.cliSessionID = outcome.sessionID ?? p.conversation.cliSessionID
                    p.conversation.codexSessionID = outcome.codexSessionID ?? p.conversation.codexSessionID
                    p.status = .done
                    if isFirst { p.plan = text }
                case .failure(let message):
                    p.conversation.messages.append(ChatMessage(role: .error, text: message))
                    // 첫 계획이 실패한 경우만 실패로 표시 (이어서 질문 실패는 기존 계획 유지)
                    p.status = p.plan == nil ? .failed : .done
                    p.errorMessage = message
                }
            }
            if let project = self.project(projectID), let p = project.planSessions?.first(where: { $0.id == planID }) {
                if isFirst, let text = p.plan { self.savePlanFile(text, plan: p, project: project) }
                if isFirst, p.autoStartWork == true {
                    if p.plan != nil {
                        self.autoStartWork(p, in: project)
                    } else {
                        Notifier.post(title: "자동 진행 멈춤 — 계획 실패", body: "\(p.title)\n\(p.errorMessage ?? "")")
                    }
                }
                self.write(p.conversation.markdown, to: self.planFolderURL(of: p, in: project), file: PlanSession.conversationFile)
            }
            self.finishTask(planID)
        }
    }

    private func savePlanFile(_ text: String, plan: PlanSession, project: Project) {
        let docs = project.documents.filter { plan.documentIDs.contains($0.id) }
        var header = "<!-- MyDog 계획 세션: \(plan.title) · \(Date().koShort) -->\n"
        header += "<!-- 문서: " + docs.map { "\($0.title) (\($0.sourceLabel))" }.joined(separator: ", ") + " -->\n\n"
        write(header + text + "\n", to: planFolderURL(of: plan, in: project), file: PlanSession.planFile)
    }

    private func updatePlan(_ projectID: UUID, _ planID: UUID, _ change: (inout PlanSession) -> Void) {
        guard let p = projects.firstIndex(where: { $0.id == projectID }),
              let i = projects[p].planSessions?.firstIndex(where: { $0.id == planID }) else { return }
        change(&projects[p].planSessions![i])
        projects[p].planSessions![i].updatedAt = Date()
        save(projectID)
    }

    // MARK: - 자동 진행

    /// 자동 진행 중인 문서 묶음 (프로젝트 → 문서). 묶음의 문서가 모두 끝나면 계획을 세운다.
    @Published private(set) var autoBatches: [UUID: Set<UUID>] = [:]

    func setAutoRun(_ on: Bool, projectID: UUID) {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[p].autoRun = on ? true : nil
        save(projectID)
    }

    /// 지금 있는 문서로 자동 진행을 시작한다.
    /// 분석이 안 끝난(실패한) 문서는 다시 분석한 뒤, 모두 끝나면 계획 → 작업 시작으로 이어진다.
    func runAutoNow(documentIDs: [UUID], in projectID: UUID, hub: MCPHub) throws {
        guard let project = project(projectID) else { return }
        let docs = project.documents.filter { documentIDs.contains($0.id) }
        guard !docs.isEmpty else { throw StoreError.message("진행할 문서가 없습니다. 문서를 추가하세요.") }
        guard autoBatches[projectID] == nil else { throw StoreError.message("이미 자동 진행 중입니다.") }
        if let busy = busyWorkSession(in: project) {
            throw StoreError.message("작업 세션 '\(busy.title)' 이 진행 중입니다. 작업이 끝나거나 종료한 뒤 다시 시도하세요.")
        }
        autoBatches[projectID] = Set(docs.map(\.id))
        for doc in docs where doc.status != .done && !isRunning(doc.id) {
            let hasSource = sourceText(of: doc, in: project) != nil
            process(docID: doc.id, projectID: projectID, hub: hub, fetch: !hasSource)
        }
        advanceAutoBatches(hub: hub)
    }

    /// 묶음의 문서가 모두 처리됐으면 → 성공한 문서와 프로젝트의 작업 디렉터리로 계획 세션 시작 (끝나면 작업 시작)
    private func advanceAutoBatches(hub: MCPHub) {
        for (projectID, ids) in autoBatches {
            guard !ids.contains(where: { isRunning($0) }) else { continue }
            autoBatches[projectID] = nil
            guard let project = project(projectID) else { continue }
            let docs = project.documents.filter { ids.contains($0.id) && $0.status == .done }
            guard !docs.isEmpty else {
                Notifier.post(title: "자동 진행 멈춤 — 문서 분석 실패", body: "\(project.name): 분석에 성공한 문서가 없습니다.")
                continue
            }
            let dirs = project.workDirectories.filter { FileManager.default.fileExists(atPath: $0.path) }
            do {
                try startPlan(documentIDs: docs.map(\.id), workDirectories: dirs, request: "",
                              in: projectID, hub: hub, autoStartWork: true)
            } catch {
                Notifier.post(title: "자동 진행 멈춤", body: error.localizedDescription)
            }
        }
    }

    /// 계획으로 작업 세션을 바로 시작한다 (시트 없이, 권한 모드 auto).
    private func autoStartWork(_ plan: PlanSession, in project: Project) {
        let fm = FileManager.default
        guard let dir = (plan.workDirectories ?? []).first(where: { fm.fileExists(atPath: $0) })
                ?? project.workDirectories.first(where: { fm.fileExists(atPath: $0.path) })?.path else {
            Notifier.post(title: "자동 진행 멈춤 — 작업 디렉터리 없음",
                          body: "\(plan.title): 계획까지 만들었습니다. 작업 디렉터리를 추가한 뒤 계획 세션에서 작업을 시작하세요.")
            return
        }
        let docs = project.documents.filter { plan.documentIDs.contains($0.id) }
        let planFile = planFolderURL(of: plan, in: project).appendingPathComponent(PlanSession.planFile)
        let prompt = WorkLauncher.planPrompt(project: project, plan: plan, planFile: planFile, docs: docs) {
            self.folderURL(of: $0, in: project)
        }
        let sessionID = UUID().uuidString.lowercased()
        let runFolder = WorkLauncher.newRunFolder(in: project)
        do {
            try WorkLauncher.start(prompt: prompt, sessionID: sessionID,
                                   workDirectory: URL(fileURLWithPath: dir, isDirectory: true),
                                   runFolder: runFolder, addDirectory: project.directory,
                                   permissionMode: "auto")
            addWorkSession(WorkSession(id: sessionID, title: plan.title, workDirectory: dir,
                                       documentIDs: docs.map(\.id), runFolder: runFolder.path, planID: plan.id),
                           to: project.id)
            Notifier.post(title: "자동 진행 — 작업 시작", body: "\(plan.title)\n\(abbreviatePath(dir))")
        } catch {
            Notifier.post(title: "자동 진행 멈춤 — 작업 시작 실패", body: error.localizedDescription)
        }
    }

    // MARK: - 작업 디렉터리

    func addWorkDirectory(_ url: URL, to projectID: UUID) throws {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw StoreError.message("디렉터리가 아닙니다: \(url.path)")
        }
        var paths = projects[p].workDirectoryPaths ?? []
        guard !paths.contains(url.path) else { return }
        paths.append(url.path)
        projects[p].workDirectoryPaths = paths
        save(projectID)
    }

    /// 목록에서만 제거한다 (디렉터리는 그대로).
    func removeWorkDirectory(_ url: URL, from projectID: UUID) {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else { return }
        projects[p].workDirectoryPaths?.removeAll { $0 == url.path }
        save(projectID)
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - 문서

    /// 문서 URL 을 추가하고 가져오기 → 분석을 시작한다.
    @discardableResult
    func addDocument(url rawURL: String, to projectID: UUID, hub: MCPHub) throws -> UUID {
        let url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: url), parsed.scheme?.hasPrefix("http") == true else {
            throw StoreError.message("올바른 URL 이 아닙니다.")
        }
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else {
            throw StoreError.message("프로젝트를 찾을 수 없습니다.")
        }
        if let existing = projects[p].documents.first(where: { $0.url == url }) {
            throw StoreError.message("이미 추가된 문서입니다: \(existing.title)")
        }
        let id = UUID()
        let last = parsed.lastPathComponent.isEmpty || parsed.lastPathComponent == "/" ? (parsed.host ?? "doc") : parsed.lastPathComponent
        let folder = Self.sanitize(last) + "-" + id.uuidString.prefix(6).lowercased()
        let doc = DocumentItem(id: id, url: url, title: url, folderName: folder)
        projects[p].documents.insert(doc, at: 0)
        save(projectID)
        if projects[p].autoRun == true { autoBatches[projectID, default: []].insert(id) }
        process(docID: id, projectID: projectID, hub: hub, fetch: true)
        return id
    }

    /// 문서 상세에서 편집 모드로 열어 달라는 요청 (목록의 ✎ · 새 문서). 상세 화면이 받아서 지운다.
    @Published var editRequest: UUID?

    static let blankDocumentTitle = "새 문서"
    static let blankDocumentMessage = "아직 내용이 없습니다. ✎ 편집에서 내용을 입력하고 저장하면 분석합니다."

    /// URL 없이 빈 문서를 만든다. 내용은 문서 상세에서 입력하고, 저장하면 분석한다.
    @discardableResult
    func createBlankDocument(in projectID: UUID) throws -> UUID {
        guard let p = projects.firstIndex(where: { $0.id == projectID }) else {
            throw StoreError.message("프로젝트를 찾을 수 없습니다.")
        }
        let id = UUID()
        var doc = DocumentItem(id: id, url: "", title: Self.blankDocumentTitle,
                               folderName: "문서-" + id.uuidString.prefix(6).lowercased())
        // 내용이 없어 계획·작업에는 쓰지 않는다 (저장하면 분석 → 완료)
        doc.status = .failed
        doc.errorMessage = Self.blankDocumentMessage
        projects[p].documents.insert(doc, at: 0)
        save(projectID)
        try? FileManager.default.createDirectory(at: folderURL(of: doc, in: projects[p]), withIntermediateDirectories: true)
        return id
    }

    /// 직접 작성한 문서를 고친다. 내용이 바뀌면 다시 분석하고, 계획에 쓰였으면 계획도 다시 만든다.
    func updateWrittenDocument(_ docID: UUID, title rawTitle: String, text: String, in projectID: UUID, hub: MCPHub) throws {
        guard let project = project(projectID),
              let doc = project.documents.first(where: { $0.id == docID }), doc.isWritten else { return }
        guard !isRunning(docID) else { throw StoreError.message("분석 중에는 고칠 수 없습니다. 끝난 뒤 다시 시도하세요.") }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw StoreError.message("내용을 입력하세요.") }
        var title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        // 제목을 비웠거나 '새 문서' 그대로면 내용 첫 줄을 제목으로
        if title.isEmpty || title == Self.blankDocumentTitle {
            title = String(body.split(separator: "\n").first?.replacingOccurrences(of: "#", with: "")
                            .trimmingCharacters(in: .whitespaces).prefix(60) ?? "") 
            if title.isEmpty { title = Self.blankDocumentTitle }
        }
        if title != doc.title {
            update(projectID, docID) { d in d.title = title; return d }
        }
        let old = sourceText(of: doc, in: project) ?? ""
        guard old.trimmingCharacters(in: .whitespacesAndNewlines) != body else { return }
        let folder = folderURL(of: doc, in: project)
        if !old.isEmpty { write(old, to: folder, file: DocumentItem.previousSourceFile) }
        write(body + "\n", to: folder, file: DocumentItem.sourceFile)
        if plans(using: docID, in: projectID).isEmpty {
            reanalyze(docID, in: projectID, hub: hub)
        } else {
            documentSourceChanged(docID, in: projectID, hub: hub)
        }
    }

    func refetch(_ docID: UUID, in projectID: UUID, hub: MCPHub) {
        guard project(projectID)?.documents.first(where: { $0.id == docID })?.isWritten != true else {
            reanalyze(docID, in: projectID, hub: hub)
            return
        }
        // 원문을 새로 받으므로 이 문서를 쓴 계획은 분석이 끝난 뒤 다시 만든다
        if !plans(using: docID, in: projectID).isEmpty { pendingPlanRegen[projectID, default: []].insert(docID) }
        process(docID: docID, projectID: projectID, hub: hub, fetch: true)
    }

    func reanalyze(_ docID: UUID, in projectID: UUID, hub: MCPHub) {
        process(docID: docID, projectID: projectID, hub: hub, fetch: false)
    }

    func cancel(_ docID: UUID) { tasks[docID]?.cancel() }

    /// 목록에서만 제거한다 (디렉터리의 파일은 남겨 둔다).
    /// 목록에서만 제거한다 (디렉터리의 파일은 남겨 둔다).
    func removeDocument(_ docID: UUID, from projectID: UUID) {
        cancel(docID)
        update(projectID, docID) { _ in nil }
    }

    /// 문서를 삭제한다: 목록에서 빼고 문서 폴더(원문·분석·대화)를 휴지통으로 옮긴다 (휴지통에서 되살릴 수 있음).
    func deleteDocument(_ docID: UUID, from projectID: UUID) throws {
        guard let project = project(projectID),
              let doc = project.documents.first(where: { $0.id == docID }) else { return }
        cancel(docID)
        let folder = folderURL(of: doc, in: project)
        // 문서 폴더가 프로젝트 폴더 안에 있을 때만 지운다 (잘못된 경로를 지우지 않도록)
        if !doc.folderName.isEmpty,
           folder.standardizedFileURL.path.hasPrefix(project.directory.standardizedFileURL.path + "/"),
           FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
        }
        update(projectID, docID) { _ in nil }
    }

    func folderURL(of doc: DocumentItem, in project: Project) -> URL {
        project.directory.appendingPathComponent(doc.folderName, isDirectory: true)
    }

    func sourceText(of doc: DocumentItem, in project: Project) -> String? {
        try? String(contentsOf: folderURL(of: doc, in: project).appendingPathComponent(DocumentItem.sourceFile), encoding: .utf8)
    }

    /// 분석 결과에 대해 이어서 질문한다.
    func ask(_ question: String, doc docID: UUID, in projectID: UUID, hub: MCPHub) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, tasks[docID] == nil,
              let doc = project(projectID)?.documents.first(where: { $0.id == docID }) else { return }
        let conversation = doc.conversation
        let cwd = folderURL(of: doc, in: project(projectID)!)
        update(projectID, docID) { d in
            d.conversation.messages.append(ChatMessage(role: .user, text: q))
            d.updatedAt = Date()
            return d
        }
        progress[docID] = "Claude 에게 질문하는 중…"
        tasks[docID] = Task { [weak self] in
            let outcome = await ClaudeRunner.run(prompt: q, conversation: conversation, cwd: cwd,
                                                 hub: hub, persist: true, useMCP: true, stage: .analysis) { [weak self] in
                self?.progress[docID] = $0
            }
            guard let self else { return }
            self.update(projectID, docID) { d in
                switch outcome.result {
                case .success(let text):
                    d.conversation.messages.append(ChatMessage(role: .assistant, text: text, toolCalls: outcome.toolCalls))
                    d.conversation.apiMessages = outcome.apiMessages
                    d.conversation.cliSessionID = outcome.sessionID ?? d.conversation.cliSessionID
                    d.conversation.codexSessionID = outcome.codexSessionID ?? d.conversation.codexSessionID
                case .failure(let message):
                    d.conversation.messages.append(ChatMessage(role: .error, text: message))
                }
                d.updatedAt = Date()
                return d
            }
            if let project = self.project(projectID), let d = project.documents.first(where: { $0.id == docID }) {
                self.write(d.conversation.markdown, to: self.folderURL(of: d, in: project), file: DocumentItem.conversationFile)
            }
            self.finishTask(docID)
        }
    }

    // MARK: - 처리 파이프라인

    private func process(docID: UUID, projectID: UUID, hub: MCPHub, fetch: Bool) {
        guard tasks[docID] == nil else { return }
        tasks[docID] = Task { [weak self] in
            guard let self else { return }
            if fetch {
                guard await self.fetch(docID, projectID, hub) else {
                    self.finishTask(docID)
                    self.advanceAutoBatches(hub: hub)
                    self.regeneratePlansIfReady(hub: hub)
                    return
                }
            }
            await self.analyze(docID, projectID, hub)
            self.finishTask(docID)
            self.advanceAutoBatches(hub: hub)
            self.regeneratePlansIfReady(hub: hub)
        }
    }

    private func finishTask(_ docID: UUID) {
        tasks[docID] = nil
        progress[docID] = nil
        objectWillChange.send()
    }

    /// 1단계: 문서를 가져와 원문.md 로 저장한다.
    /// 순서: Dooray API 직접 호출 → mcp.json 의 documentRules → Claude 가 MCP 도구로 조회
    private func fetch(_ docID: UUID, _ projectID: UUID, _ hub: MCPHub) async -> Bool {
        guard let project = project(projectID),
              let doc = project.documents.first(where: { $0.id == docID }) else { return false }
        setStatus(projectID, docID, .fetching)

        if let ref = DoorayReference.parse(doc.url) {
            progress[docID] = "Dooray 에서 문서를 가져오는 중…"
            do {
                let client = try DoorayClient.fromEnvironment()
                let fetched = try await client.fetch(ref, sourceURL: doc.url)
                write(fetched.markdown, to: folderURL(of: doc, in: project), file: DocumentItem.sourceFile)
                update(projectID, docID) { d in
                    d.title = String(fetched.title.prefix(100))
                    d.errorMessage = nil
                    return d
                }
                return true
            } catch {
                fail(projectID, docID, error.localizedDescription)
                return false
            }
        }

        progress[docID] = "MCP 로 문서를 가져오는 중…"
        if hub.connectedServers.isEmpty {
            fail(projectID, docID, "Dooray 위키/업무 URL 이 아니고, 연결된 MCP 서버도 없어 문서를 가져올 수 없습니다.")
            return false
        }

        // 규칙이 있으면 앱이 도구를 직접 호출한다 (Claude 를 거치지 않음).
        if let match = hub.rule(for: doc.url) {
            return await fetchDirect(doc, project, rule: match.rule, arguments: match.arguments, hub: hub)
        }

        // 규칙이 없으면 Claude 가 알맞은 도구를 골라 조회한다.
        let prompt = """
        아래 Dooray 문서를 MCP 도구로 조회하세요.
        URL: \(doc.url)

        - 이 문서의 제목과 본문 전체를 가져오는 도구를 호출하세요. 필요하면 URL 에서 ID 를 추출해 사용하세요.
        - 본문을 요약하거나 다시 쓰지 마세요. 조회만 하면 됩니다.
        - 조회가 끝나면 다른 설명 없이 첫 줄에 문서 제목만 쓰세요. 조회에 실패했다면 첫 줄에 "실패:" 와 이유를 쓰세요.
        """
        let outcome = await ClaudeRunner.run(prompt: prompt, conversation: nil, cwd: folderURL(of: doc, in: project),
                                             hub: hub, persist: false, useMCP: true) { [weak self] in
            self?.progress[docID] = $0
        }

        let answer: String
        switch outcome.result {
        case .success(let text): answer = text
        case .failure(let message):
            fail(projectID, docID, message)
            return false
        }
        let firstLine = answer.split(separator: "\n").first.map(String.init)?
            .replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespaces) ?? ""

        guard !outcome.toolOutputs.isEmpty, !firstLine.hasPrefix("실패") else {
            fail(projectID, docID, firstLine.isEmpty ? "MCP 도구로 문서를 가져오지 못했습니다." : firstLine)
            return false
        }

        let title = firstLine.isEmpty ? doc.url : String(firstLine.prefix(100))
        saveSource(doc, project, title: title, outputs: outcome.toolOutputs)
        return true
    }

    /// 규칙에 따라 MCP 도구를 직접 호출해 원문을 가져온다.
    private func fetchDirect(_ doc: DocumentItem, _ project: Project, rule: DocumentRule,
                             arguments: [String: String], hub: MCPHub) async -> Bool {
        guard let server = hub.server(named: rule.server), server.status == .connected else {
            fail(project.id, doc.id, "'\(rule.server)' 서버가 연결되어 있지 않습니다.")
            return false
        }
        guard let tool = server.tools.first(where: { $0.name == rule.tool }) else {
            fail(project.id, doc.id, "'\(rule.server)' 서버에 '\(rule.tool)' 도구가 없습니다. mcp.json 의 documentRules 를 확인하세요.")
            return false
        }
        progress[doc.id] = "\(rule.server) › \(rule.tool) 호출 중…"
        let args = Self.typedArguments(arguments, schema: tool.inputSchema)
        do {
            let r = try await server.callTool(name: rule.tool, arguments: args)
            if r.isError {
                fail(project.id, doc.id, "\(rule.tool) 오류: \(r.text.prefix(300))")
                return false
            }
            let title = Self.extractTitle(from: r.text) ?? doc.url
            let record = ToolCallRecord(server: rule.server, tool: rule.tool, isError: false)
            saveSource(doc, project, title: title, outputs: [(record, r.text)])
            return true
        } catch {
            fail(project.id, doc.id, "\(rule.tool) 호출 실패: \(error.localizedDescription)")
            return false
        }
    }

    private func saveSource(_ doc: DocumentItem, _ project: Project, title: String,
                            outputs: [(record: ToolCallRecord, text: String)]) {
        let now = Date().koShort
        var source = "# \(title)\n\n- URL: \(doc.url)\n- 가져온 시각: \(now)\n"
        for output in outputs {
            source += "\n---\n\n<!-- MCP: \(output.record.server) › \(output.record.tool) -->\n\n\(output.text)\n"
        }
        write(source, to: folderURL(of: doc, in: project), file: DocumentItem.sourceFile)
        update(project.id, doc.id) { d in
            d.title = String(title.prefix(100))
            d.errorMessage = nil
            return d
        }
    }

    /// 도구 inputSchema 의 타입에 맞게 문자열 인자를 숫자/불리언으로 바꾼다.
    static func typedArguments(_ args: [String: String], schema: Value) -> [String: Value] {
        let props = schema.objectValue?["properties"]?.objectValue ?? [:]
        var result: [String: Value] = [:]
        for (key, raw) in args {
            switch props[key]?.objectValue?["type"]?.stringValue {
            case "integer": result[key] = Int(raw).map(Value.int) ?? .string(raw)
            case "number": result[key] = Double(raw).map(Value.double) ?? .string(raw)
            case "boolean": result[key] = .bool(raw == "true")
            default: result[key] = .string(raw)
            }
        }
        return result
    }

    /// 도구 결과(JSON 이면)에서 제목을 찾는다. Dooray 는 보통 `subject`.
    static func extractTitle(from text: String) -> String? {
        guard let data = text.data(using: .utf8),
              let value = try? JSONDecoder().decode(Value.self, from: data) else {
            return text.split(separator: "\n").first.map { String($0).replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespaces) }
        }
        func search(_ v: Value, depth: Int) -> String? {
            guard depth < 4 else { return nil }
            if let obj = v.objectValue {
                for key in ["subject", "title", "name"] {
                    if let s = obj[key]?.stringValue, !s.isEmpty { return s }
                }
                for key in ["result", "page", "post", "data", "content"] {
                    if let inner = obj[key], let s = search(inner, depth: depth + 1) { return s }
                }
            }
            return nil
        }
        return search(value, depth: 0)
    }

    /// 2단계: 원문.md 를 Claude 에게 보내 분석하고 분석.md 로 저장한다. (대화는 새로 시작)
    private func analyze(_ docID: UUID, _ projectID: UUID, _ hub: MCPHub) async {
        guard let project = project(projectID),
              let doc = project.documents.first(where: { $0.id == docID }) else { return }
        guard let source = sourceText(of: doc, in: project) else {
            fail(projectID, docID, "\(DocumentItem.sourceFile) 이 없습니다. 원문을 다시 가져오세요.")
            return
        }
        setStatus(projectID, docID, .analyzing)
        progress[docID] = "\(AIStage.analysis.provider.label) 가 문서를 분석하는 중…"

        let prompt = """
        다음은 \(doc.isWritten ? "사용자가 직접 작성한 문서" : "MCP 로 가져온 Dooray 문서 원문")입니다. 이 문서를 분석해 주세요.

        다음 순서로 정리하세요.
        1. 핵심 요약 (3~5줄)
        2. 주요 내용
        3. 결정 사항과 할 일 (담당자·기한이 있으면 함께)
        4. 확인이 필요한 점이나 리스크

        <document url="\(doc.sourceLabel)">
        \(source)
        </document>
        """
        let outcome = await ClaudeRunner.run(prompt: prompt, conversation: nil, cwd: folderURL(of: doc, in: project),
                                             hub: hub, persist: true, useMCP: false, stage: .analysis) { [weak self] in
            self?.progress[docID] = $0
        }

        update(projectID, docID) { d in
            var conversation = Conversation()
            conversation.messages.append(ChatMessage(role: .user, text: "문서 분석 요청"))
            switch outcome.result {
            case .success(let text):
                conversation.messages.append(ChatMessage(role: .assistant, text: text, toolCalls: outcome.toolCalls))
                conversation.apiMessages = outcome.apiMessages
                conversation.cliSessionID = outcome.sessionID
                conversation.codexSessionID = outcome.codexSessionID
                d.status = .done
                d.errorMessage = nil
                d.changedAt = nil
                d.changeSummary = nil
            case .failure(let message):
                conversation.messages.append(ChatMessage(role: .error, text: message))
                d.status = .failed
                d.errorMessage = message
            }
            d.conversation = conversation
            d.updatedAt = Date()
            return d
        }
        if case .success(let text) = outcome.result {
            let folder = folderURL(of: doc, in: project)
            write("# \(doc.title) — 분석\n\n- 출처: \(doc.sourceLabel)\n\n\(text)\n", to: folder, file: DocumentItem.analysisFile)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(DocumentItem.conversationFile))
        }
    }

    // MARK: - 상태 갱신/저장

    private func setStatus(_ projectID: UUID, _ docID: UUID, _ status: DocumentItem.Status) {
        update(projectID, docID) { d in
            d.status = status
            d.errorMessage = nil
            d.updatedAt = Date()
            return d
        }
    }

    private func fail(_ projectID: UUID, _ docID: UUID, _ message: String) {
        update(projectID, docID) { d in
            d.status = .failed
            d.errorMessage = message
            d.updatedAt = Date()
            return d
        }
    }

    /// 문서 하나를 수정(또는 nil 을 돌려주면 삭제)하고 project.json 에 저장한다.
    private func update(_ projectID: UUID, _ docID: UUID, _ change: (inout DocumentItem) -> DocumentItem?) {
        guard let p = projects.firstIndex(where: { $0.id == projectID }),
              let d = projects[p].documents.firstIndex(where: { $0.id == docID }) else { return }
        var doc = projects[p].documents[d]
        if let updated = change(&doc) {
            projects[p].documents[d] = updated
        } else {
            projects[p].documents.remove(at: d)
        }
        save(projectID)
    }

    private func save(_ projectID: UUID) {
        guard let project = project(projectID) else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(project) else { return }
        try? data.write(to: project.directory.appendingPathComponent(Project.fileName), options: .atomic)
    }

    private func write(_ text: String, to folder: URL, file: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? text.write(to: folder.appendingPathComponent(file), atomically: true, encoding: .utf8)
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// 파일/폴더 이름으로 쓸 수 없는 문자를 제거한다.
    static func sanitize(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
        return String(cleaned.prefix(80))
    }
}

enum StoreError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let m) = self { return m }
        return nil
    }
}
