import SwiftUI

/// 3단 구성: 사이드바 | 목록 | 상세.
/// - 지금(실행 중·입력 대기·전체)과 기타 폴더: 세션 목록 → 대화
/// - 프로젝트: 작업 디렉터리·문서·계획·작업 세션·관련 세션 → 각각의 상세
struct ContentView: View {
    @Environment(SessionStore.self) private var store
    @EnvironmentObject private var projects: ProjectStore
    @SceneStorage("sidebar") private var savedFilter: String?
    @State private var filter: SidebarItem? = .live
    /// 도구 필터 (nil = 모두)
    @State private var source: SessionSource?
    @State private var selection: Set<SessionSummary.ID> = []
    @State private var query = ""

    // 프로젝트 화면의 선택 (하나만)
    @State private var docID: UUID?
    @State private var workSessionID: String?
    @State private var planID: UUID?
    @State private var changeSelection: ChangeSelection?
    @State private var relatedSession: SessionSummary.ID?
    @State private var archiveSelection: ArchiveSelection?
    /// 프로젝트를 바꾼 뒤 고를 결과 단계 (알림을 눌러 다른 화면에서 왔을 때)
    @State private var pendingResult: String?

    private var projectID: UUID? {
        if case .project(let id) = filter { return id }
        return nil
    }

    private var filtered: [SessionSummary] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return store.sessions.filter { s in
            if let source, s.source != source { return false }
            switch filter ?? .all {
            case .all: break
            case .live: if store.live[s.sessionId] == nil { return false }
            case .waiting: if store.live[s.sessionId]?.needsInput != true { return false }
            case .project(let id): if projects.project(forPath: s.cwd)?.id != id { return false }
            case .folder(let dir): if s.projectDir != dir { return false }
            }
            guard !q.isEmpty else { return true }
            return [s.title, s.firstPrompt, s.cwd, s.sessionId, s.gitBranch, store.live[s.sessionId]?.name]
                .contains { $0?.localizedCaseInsensitiveContains(q) == true }
        }
    }

    /// 기타 폴더를 보고 있으면 그 폴더의 작업 경로
    private var currentFolderPath: String? {
        guard case .folder(let dir) = filter else { return nil }
        return store.sessions.first { $0.projectDir == dir && $0.cwd != nil }?.cwd
    }

    var body: some View {
        VStack(spacing: 0) {
            splitView
            Divider()
            StatusBar()
        }
    }

    private var splitView: some View {
        NavigationSplitView {
            SidebarView(selection: $filter)
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 360)
        } content: {
            Group {
                if let projectID {
                    DocumentListView(projectID: projectID, selection: $docID,
                                     selectedSession: $workSessionID, selectedPlan: $planID,
                                     changeSelection: $changeSelection, relatedSession: $relatedSession,
                                     archiveSelection: $archiveSelection, search: query)
                } else {
                    SessionListView(sessions: filtered, selection: $selection)
                        .toolbar {
                            NewSessionButton(source: source ?? .claude, folder: currentFolderPath)
                            Picker("도구", selection: $source) {
                                Text("모든 도구").tag(SessionSource?.none)
                                ForEach(SessionSource.allCases, id: \.self) { Text($0.title).tag(SessionSource?.some($0)) }
                            }
                            .pickerStyle(.segmented)
                            .help("도구로 거르기")
                        }
                }
            }
            .navigationSplitViewColumnWidth(min: 300, ideal: 380, max: 600)
            .searchable(text: $query, placement: .toolbar,
                        prompt: projectID == nil ? "제목, 요청, 경로 검색" : "문서 제목, 내용, URL 검색")
        } detail: {
            if let projectID {
                projectDetail(projectID)
            } else if selection.count == 1, let s = store.sessions.first(where: { selection.contains($0.id) }) {
                TranscriptView(session: s)
                    .id(s.id)
            } else if selection.count > 1 {
                MultiSelectionView(sessions: store.sessions.filter { selection.contains($0.id) })
            } else {
                ContentUnavailableView(
                    "세션을 선택하세요",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("왼쪽 목록에서 세션을 고르면 대화 내용이 표시됩니다.")
                )
            }
        }
        .navigationTitle("AI Work")
        .onChange(of: filter) {
            docID = nil; workSessionID = nil; planID = nil; changeSelection = nil; relatedSession = nil; archiveSelection = nil
            savedFilter = filter.flatMap(Self.encode)
            // 기타 폴더의 세션 수는 모든 도구 기준이라, 도구 필터가 걸려 있으면 목록이 비어 보일 수 있다
            if case .folder = filter { source = nil }
            if let pending = pendingResult {
                pendingResult = nil
                changeSelection = .result(session: pending)
            }
        }
        // 리뷰가 끝나면: 그 프로젝트를 보고 있을 때만 결과 단계를 고른다 (다른 화면은 그대로, 알림으로 안내)
        .onReceive(projects.$resultRequest) { id in
            guard let id else { return }
            projects.resultRequest = nil
            if let projectID, projects.projectID(ofWorkSession: id) == projectID {
                changeSelection = .result(session: id)
            }
        }
        // 알림을 누르면 그 작업 세션의 결과로 간다
        .onReceive(NotificationCenter.default.publisher(for: Notifier.openWorkResult)) { note in
            guard let id = note.object as? String, let target = projects.projectID(ofWorkSession: id) else { return }
            if projectID == target {
                changeSelection = .result(session: id)
            } else {
                pendingResult = id
                filter = .project(target)
            }
        }
        .onChange(of: docID) { if docID != nil { archiveSelection = nil; workSessionID = nil; planID = nil; changeSelection = nil; relatedSession = nil } }
        .onChange(of: changeSelection) { if changeSelection != nil { archiveSelection = nil; docID = nil; planID = nil; relatedSession = nil } }
        .onChange(of: relatedSession) { if relatedSession != nil { archiveSelection = nil; docID = nil; workSessionID = nil; planID = nil; changeSelection = nil } }
        .onAppear {
            if let restored = savedFilter.flatMap(Self.decode) { filter = restored }
        }
        // 삭제 요청은 묻지 않고 바로 휴지통으로 옮긴다 (휴지통에서 되돌릴 수 있다).
        .onChange(of: store.pendingDelete) { _, sessions in
            guard !sessions.isEmpty else { return }
            store.pendingDelete = []
            selection.subtract(sessions.map(\.id))
            store.delete(sessions)
        }
        .alert(
            "오류",
            isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })
        ) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    @ViewBuilder
    private func projectDetail(_ projectID: UUID) -> some View {
        let project = projects.project(projectID)
        if let archiveSelection, let project,
           let entry = project.archive?.first(where: { $0.id == archiveSelection.archiveID }) {
            ArchiveDetailView(project: project, entry: entry, selection: $archiveSelection)
        } else if let relatedSession, let s = store.sessions.first(where: { $0.id == relatedSession }) {
            TranscriptView(session: s)
                .id(s.id)
        } else if let changeSelection, let project,
                  let session = project.workSessions?.first(where: { $0.id == changeSelection.sessionID }) {
            switch changeSelection {
            case .file(_, let path): FileDiffView(session: session, path: path).id(changeSelection)
            case .review(_, let round): ReviewDetailView(session: session, round: round).id(changeSelection)
            case .result: ResultDetailView(session: session, changeSelection: $changeSelection).id(changeSelection)
            }
        } else if let planID, let project, project.planSessions?.contains(where: { $0.id == planID }) == true {
            PlanDetailView(projectID: project.id, planID: planID) { self.planID = nil }
                .id(planID)
        } else if let workSessionID, let project,
                  let session = project.workSessions?.first(where: { $0.id == workSessionID }) {
            SessionDetailView(project: project, session: session)
                .id(session.id)
        } else {
            DocumentDetailView(projectID: projectID, docID: docID)
        }
    }

    /// 사이드바 선택을 창 상태로 저장 (프로젝트는 ID, 기타 폴더는 키)
    private static func encode(_ item: SidebarItem) -> String {
        switch item {
        case .live: return "live"
        case .waiting: return "waiting"
        case .all: return "all"
        case .project(let id): return "project:" + id.uuidString
        case .folder(let dir): return "folder:" + dir
        }
    }

    private static func decode(_ text: String) -> SidebarItem? {
        switch text {
        case "live": return .live
        case "waiting": return .waiting
        case "all": return .all
        default:
            if text.hasPrefix("project:") { return UUID(uuidString: String(text.dropFirst(8))).map(SidebarItem.project) }
            if text.hasPrefix("folder:") { return .folder(String(text.dropFirst(7))) }
            return nil
        }
    }
}

/// 목록에서 여러 세션을 골랐을 때 상세 영역에 보이는 요약.
private struct MultiSelectionView: View {
    @Environment(SessionStore.self) private var store
    let sessions: [SessionSummary]

    var body: some View {
        let deletable = store.deletable(sessions)
        let skipped = sessions.count - deletable.count
        ContentUnavailableView {
            Label("\(sessions.count)개 세션 선택됨", systemImage: "checklist")
        } description: {
            if skipped > 0 {
                Text("실행 중이거나 기록 파일이 없는 \(skipped)개 세션은 삭제 대상에서 제외됩니다.")
            } else {
                Text("⌘-클릭 또는 ⇧-클릭으로 선택을 바꿀 수 있습니다.")
            }
        } actions: {
            Button("\(deletable.count)개 세션을 휴지통으로 이동", systemImage: "trash", role: .destructive) {
                store.pendingDelete = deletable
            }
            .disabled(deletable.isEmpty)
        }
    }
}

/// 세션 목록 툴바의 "새 세션" 버튼. 폴더를 고르면 설정된 터미널에서 `claude`(또는 `codex`)를 시작한다.
/// 기타 폴더를 보고 있으면 누르자마자 그 폴더에서, 아니면 폴더를 묻는다. ▾ 메뉴에는 최근 작업 폴더가 나온다.
private struct NewSessionButton: View {
    @Environment(SessionStore.self) private var store
    let source: SessionSource
    let folder: String?
    @AppStorage("terminal") private var terminal = TerminalApp.defaultApp.rawValue

    /// 최근에 쓴 작업 폴더 (중복 제거, 존재하는 것만, 최대 10개)
    private var recentFolders: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for s in store.sessions.sorted(by: { $0.modifiedAt > $1.modifiedAt }) {
            guard let cwd = s.cwd, seen.insert(cwd).inserted,
                  FileManager.default.fileExists(atPath: cwd) else { continue }
            result.append(cwd)
            if result.count == 10 { break }
        }
        return result
    }

    var body: some View {
        Menu {
            if let folder {
                Button("\((folder as NSString).lastPathComponent)에서 시작") { start(at: folder) }
                Divider()
            }
            Section("최근 폴더") {
                ForEach(recentFolders, id: \.self) { path in
                    Button((path as NSString).lastPathComponent) { start(at: path) }
                        .help(path)
                }
            }
            Divider()
            Button("폴더 선택…") { chooseFolder() }
        } label: {
            Label("새 세션", systemImage: "plus.bubble")
        } primaryAction: {
            if let folder { start(at: folder) } else { chooseFolder() }
        }
        .help(folder.map { "\(abbreviatePath($0))에서 새 \(source.title) 세션을 터미널로 시작 · ▾ 최근 폴더" }
              ?? "폴더를 골라 새 \(source.title) 세션을 터미널로 시작 · ▾ 최근 폴더")
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "여기서 시작"
        panel.message = "새 \(source.title) 세션을 시작할 폴더를 고르세요"
        if let first = recentFolders.first { panel.directoryURL = URL(fileURLWithPath: first) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        start(at: url.path)
    }

    private func start(at path: String) {
        do {
            try TerminalLauncher.startNewSession(source, at: path, in: TerminalApp(rawValue: terminal) ?? .defaultApp)
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }
}
