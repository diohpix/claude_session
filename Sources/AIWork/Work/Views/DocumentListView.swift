import SwiftUI

struct DocumentListView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var monitor: ClaudeSessionMonitor
    let projectID: UUID?
    @Binding var selection: UUID?
    @Binding var selectedSession: String?
    @Binding var selectedPlan: UUID?
    @Binding var changeSelection: ChangeSelection?
    /// 관련 세션 중 고른 것
    @Binding var relatedSession: SessionSummary.ID?
    /// "지난 문서"에서 고른 항목
    @Binding var archiveSelection: ArchiveSelection?
    let search: String
    @Environment(SessionStore.self) private var sessionStore
    @State private var showAdd = false
    @State private var startWork: StartWorkRequest?
    @State private var startPlan: PlanRequest?
    /// 삭제 확인 대상
    @State private var deletingDoc: DocumentItem?
    @State private var deletingDir: URL?
    /// 작업 세션 카드 펼침 (지정하지 않으면 선택한/최근 세션만 펼침)
    @State private var expandedSessions: [String: Bool] = [:]
    /// 관련 세션을 몇 개까지 보여 줄지
    @State private var relatedLimit = 8
    /// 실행 스크립트에서 읽은 작업 세션 ID (그릴 때마다 디스크를 읽지 않도록 담아 둔다)
    @State private var startedIDs: Set<String> = []
    /// "지난 문서" (보관한 작업) 보기
    @State private var showArchive = false
    /// 보관 확인 대상
    @State private var archiving: WorkSession?
    /// 카드 안 "변경된 파일" 펼침 (SessionPipelineSteps 와 같은 값)
    @AppStorage("pipeline.filesExpanded") private var filesExpanded = true

    struct PlanRequest: Identifiable {
        let id = UUID()
        var documentIDs: Set<UUID>?
    }
    @State private var alertMessage: String?

    var body: some View {
        Group {
            if let project = store.project(projectID) {
                list(project)
                    .navigationTitle(project.name)
                    .navigationSubtitle(showArchive
                                        ? "지난 문서 · 보관한 작업 \((project.archive ?? []).count)개"
                                        : "문서 \(project.documents.count)개 · 작업 디렉터리 \(project.workDirectories.count)개"
                                        + (store.autoBatches[project.id] != nil ? " · 자동 진행 중" : ""))
                    .toolbar {
                        ToolbarItem {
                            archiveToggle(project)
                        }
                        ToolbarItem {
                            autoRunButton(project)
                        }
                    }
                    .onChange(of: projectID) { showArchive = false }
                    .confirmationDialog("이 작업을 보관할까요?", isPresented: Binding(
                        get: { archiving != nil }, set: { if !$0 { archiving = nil } }), presenting: archiving) { session in
                        Button("보관") { archive(session, project) }
                        Button("취소", role: .cancel) { archiving = nil }
                    } message: { session in
                        Text("\(session.title)\n\n작업 세션과 그 계획·문서를 목록에서 빼서 '지난 문서'로 옮깁니다. 진행 중인 다른 작업이 쓰는 계획·문서는 목록에 남습니다. 파일은 지우지 않습니다.")
                    }
                    .sheet(isPresented: $showAdd) {
                        AddDocumentSheet(projectID: project.id) { selection = $0 }
                    }
                    .sheet(item: $startWork) { request in
                        StartWorkSheet(projectID: project.id, request: request)
                    }
                    .sheet(item: $startPlan) { request in
                        StartPlanSheet(projectID: project.id, initialDocumentIDs: request.documentIDs) { id in
                            selectPlan(id)
                        }
                    }
                    .alert("알림", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
                        Button("확인") { alertMessage = nil }
                    } message: {
                        Text(alertMessage ?? "")
                    }
            } else {
                ContentUnavailableView("프로젝트를 선택하세요", systemImage: "folder",
                                       description: Text("왼쪽에서 프로젝트를 선택하거나 새로 만드세요."))
            }
        }
    }

    @ViewBuilder
    private func list(_ project: Project) -> some View {
        if showArchive { archiveList(project) } else { activeList(project) }
    }

    /// 지난 문서: 보관한 작업마다 문서 · 계획 · 작업 대화 · 결과
    private func archiveList(_ project: Project) -> some View {
        let entries = (project.archive ?? []).filter { $0.matches(search) }
        return List {
            ZoneHeader(title: "지난 문서", subtitle: "리뷰까지 끝나 보관한 작업 — 문서와 AI 진행 결과", icon: "archivebox")
            if entries.isEmpty {
                Text(search.isEmpty ? "보관한 작업이 없습니다. 작업 세션의 메뉴나 결과 화면에서 '보관'을 누르면 여기로 옮겨집니다."
                                    : "검색 결과가 없습니다.")
                    .font(.caption).foregroundStyle(.secondary).padding(8)
                    .panelRow()
            }
            ForEach(entries) { entry in
                ArchivedWorkPanel(entry: entry, selection: Binding(
                    get: { archiveSelection },
                    set: { selectArchived($0) }))
                    .panelRow()
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func archiveToggle(_ project: Project) -> some View {
        let count = (project.archive ?? []).count
        return Toggle(isOn: Binding(get: { showArchive }, set: { on in
            showArchive = on
            if !on { archiveSelection = nil }
        })) {
            Label(count > 0 ? "지난 문서 \(count)" : "지난 문서", systemImage: "archivebox")
                .labelStyle(.titleAndIcon)
        }
        .toggleStyle(.button)
        .help(showArchive ? "현재 문서로 돌아가기" : "보관한 작업의 문서와 AI 진행 결과 보기")
    }

    private func selectArchived(_ item: ArchiveSelection?) {
        selection = nil
        selectedSession = nil
        selectedPlan = nil
        changeSelection = nil
        relatedSession = nil
        archiveSelection = item
    }

    private func archive(_ session: WorkSession, _ project: Project) {
        archiving = nil
        if selectedSession == session.id { selectedSession = nil }
        if changeSelection?.sessionID == session.id { changeSelection = nil }
        do { try store.archiveWork(session.id, in: project.id) }
        catch { alertMessage = error.localizedDescription }
    }

    private func activeList(_ project: Project) -> some View {
        let docs = project.documents.filter { $0.matches(search) }
        return List(selection: $selection) {
            ZoneHeader(title: "준비", subtitle: "직접 추가 — 소스코드 디렉터리와 Dooray 문서", icon: "tray.and.arrow.down")

            // 작업 디렉터리
            GroupPanel(title: "작업 디렉터리", icon: "folder", count: project.workDirectories.count) {
                Button { addDirectory(project) } label: { Image(systemName: "plus") }
                    .help("작업 디렉터리 추가")
            } content: {
                ForEach(project.workDirectories, id: \.path) { dir in
                    WorkDirectoryRow(directory: dir)
                        .groupCard(selected: false, padding: 8)
                        .hoverDelete("목록에서 제거 (폴더는 유지)") { deletingDir = dir }
                        .contextMenu {
                            Button("이 디렉터리에서 작업 시작…") { startWork = StartWorkRequest(directoryPath: dir.path) }
                                .disabled(project.documents.isEmpty)
                            Divider()
                            Button("터미널에서 열기") { WorkLauncher.openTerminal(at: dir) }
                            Button("Finder 에서 열기") { store.revealInFinder(dir) }
                            Divider()
                            Button("목록에서 제거 (폴더는 유지)…", role: .destructive) { deletingDir = dir }
                        }
                }
                if project.workDirectories.isEmpty {
                    PanelEmptyButton("소스코드 디렉터리 추가 (폴더를 끌어다 놓기도 가능)", icon: "folder.badge.plus") {
                        addDirectory(project)
                    }
                }
            }
            .panelRow()

            // 문서
            GroupPanel(title: "문서", icon: "doc.text", count: project.documents.count) {
                Button { startPlan = PlanRequest() } label: { Label("계획 생성", systemImage: "sparkles") }
                    .help("관련 문서로 작업 계획 만들기")
                    .disabled(project.documents.isEmpty)
                Menu {
                    Button("Dooray URL 추가…", systemImage: "link") { showAdd = true }
                    Button("직접 작성", systemImage: "square.and.pencil") { createBlank(project) }
                } label: {
                    Image(systemName: "plus")
                } primaryAction: {
                    showAdd = true
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.visible)
                .fixedSize()
                .help("문서 추가 — 클릭: Dooray URL, ▾: 직접 작성")
            } content: {
                ForEach(docs) { doc in
                    DocumentRow(doc: doc, running: store.isRunning(doc.id) || store.isChecking(doc.id),
                                progress: store.isChecking(doc.id) ? "Dooray 에서 변경 확인 중…" : store.progress[doc.id])
                        .groupCard(selected: selection == doc.id)
                        .hoverActions([
                            doc.isWritten
                                ? HoverAction(icon: "square.and.pencil", help: "편집",
                                              disabled: store.isRunning(doc.id)) { edit(doc) }
                                : HoverAction(icon: "arrow.triangle.2.circlepath", help: "갱신 — Dooray 에서 다시 받아 변경 확인",
                                              disabled: !canCheck(doc)) { checkUpdate(doc, project) },
                            HoverAction(icon: "trash", help: "문서 삭제", color: .red) { deletingDoc = doc },
                        ])
                        // 목록 기본 선택 강조 대신 카드 테두리로 선택을 보여 준다
                        .onTapGesture { selectDocument(doc.id) }
                        .contextMenu { menu(doc, project) }
                }
                if project.documents.isEmpty {
                    PanelEmptyButton("Dooray 위키·업무 URL 추가 (끌어다 놓기도 가능)", icon: "doc.badge.plus") {
                        showAdd = true
                    }
                    PanelEmptyButton("직접 작성 (빈 문서에 내용 입력)", icon: "square.and.pencil") {
                        createBlank(project)
                    }
                }
            }
            .panelRow()

            ZoneHeader(title: "AI 진행", subtitle: "자동 생성 — 계획 · 작업 · 변경 · 리뷰",
                       icon: "sparkles", tint: .aiTint)
                .padding(.top, 8)

            if (project.planSessions ?? []).isEmpty && (project.workSessions ?? []).isEmpty {
                GroupPanel(title: "아직 없음", icon: "sparkles", tint: .aiTint) {
                    EmptyView()
                } content: {
                    Text("문서 패널의 '계획 생성' 이나 툴바의 '자동 진행' 을 누르면 계획 세션과 작업 세션이 여기에 만들어집니다.")
                        .font(.caption).foregroundStyle(.secondary).padding(4)
                }
                .panelRow()
            }

            // 계획 세션
            if let plans = project.planSessions, !plans.isEmpty {
                let running = plans.contains { store.isRunning($0.id) }
                GroupPanel(title: "계획", icon: "list.bullet.clipboard", count: nil, tint: .aiTint) {
                    if running { Text("작성 중").foregroundStyle(.orange) }
                } content: {
                    ForEach(plans) { plan in
                        PlanSessionRow(plan: plan,
                                       running: store.isRunning(plan.id),
                                       progress: store.progress[plan.id],
                                       isSelected: selectedPlan == plan.id,
                                       select: { selectPlan(plan.id) })
                        .contextMenu { planMenu(plan, project) }
                        // 작업 세션이 아직 없으면 계획 바로 아래에서 시작
                        if (project.workSessions ?? []).isEmpty {
                            planStartButton(plan)
                        }
                    }
                }
                .panelRow()
            }

            // 작업 세션 (세션마다 작업 → 변경된 파일 → 리뷰)
            if let sessions = project.workSessions, !sessions.isEmpty {
                let running = sessions.filter { monitor.live[$0.id] != nil }.count
                let focusID = focusSession(project)?.id
                GroupPanel(title: "작업 세션", icon: "terminal", count: sessions.count, tint: .aiTint) {
                    if running > 0 { Text("진행 중 \(running)").foregroundStyle(.orange) }
                } content: {
                    ForEach(sortedSessions(sessions)) { session in
                        WorkSessionCard(session: session,
                                        live: monitor.live[session.id],
                                        activity: monitor.activity[session.id],
                                        hidden: monitor.hidden.contains(session.id),
                                        isSelected: selectedSession == session.id
                                            || changeSelection?.sessionID == session.id,
                                        expanded: Binding(
                                            get: { expandedSessions[session.id] ?? (session.id == focusID) },
                                            set: { expandedSessions[session.id] = $0 }),
                                        changeSelection: $changeSelection,
                                        open: { openSession(session, project) },
                                        select: { selectSession(session) })
                        .contextMenu { sessionMenu(session, project) }
                    }
                }
                .panelRow()
                // 목록 행은 줄어든 높이를 다시 재지 않으므로, 접고 펼 때 행을 새로 만든다
                .id(sessionsLayoutKey(sessions, focusID: focusID))
            }

            // 이 프로젝트에서 만든 계획·문서·이전 작업 세션
            let related = relatedSessions(project)
            if !related.isEmpty {
                GroupPanel(title: "관련 세션", icon: "bubble.left.and.bubble.right", count: related.count) {
                    EmptyView()
                } content: {
                    ForEach(related.prefix(relatedLimit)) { s in
                        RelatedSessionRow(session: s, live: sessionStore.live[s.sessionId])
                            .groupCard(selected: relatedSession == s.id, padding: 8)
                            .onTapGesture { selectRelated(s.id) }
                    }
                    if related.count > relatedLimit {
                        Button("\(related.count - relatedLimit)개 더 보기") { relatedLimit += 20 }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .padding(4)
                    }
                }
                .panelRow()
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // 계획을 새로 만들면 작업 세션 목록이 비워지므로 목록이 바뀔 때도 다시 읽는다
        .task(id: [project.id.uuidString] + (project.workSessions ?? []).map(\.id)) {
            startedIDs = WorkLauncher.startedSessionIDs(in: project)
        }
        // 선택한 문서는 Delete 키로 삭제
        .onDeleteCommand {
            if let id = selection, let doc = project.documents.first(where: { $0.id == id }) { deletingDoc = doc }
        }
        .confirmationDialog("문서를 삭제할까요?", isPresented: Binding(
            get: { deletingDoc != nil }, set: { if !$0 { deletingDoc = nil } }), presenting: deletingDoc) { doc in
            Button("삭제", role: .destructive) { deleteDocument(doc, project) }
            Button("취소", role: .cancel) { deletingDoc = nil }
        } message: { doc in
            Text("\(doc.title)\n\n목록에서 빼고 원문·분석·대화 파일이 있는 문서 폴더를 휴지통으로 옮깁니다. 계획·작업 세션 기록은 남습니다.")
        }
        .confirmationDialog("작업 디렉터리를 목록에서 제거할까요?", isPresented: Binding(
            get: { deletingDir != nil }, set: { if !$0 { deletingDir = nil } }), presenting: deletingDir) { dir in
            Button("목록에서 제거", role: .destructive) {
                store.removeWorkDirectory(dir, from: project.id)
                deletingDir = nil
            }
            Button("취소", role: .cancel) { deletingDir = nil }
        } message: { dir in
            Text("\(abbreviatePath(dir.path))\n\n소스코드 폴더는 지우지 않고 목록에서만 뺍니다.")
        }
        .onAppear { monitor.watched = Set((project.workSessions ?? []).map(\.id)) }
        .onChange(of: project.workSessions ?? []) { monitor.watched = Set((project.workSessions ?? []).map(\.id)) }
        .dropDestination(for: URL.self) { urls, _ in
            var handled = false
            for url in urls {
                if url.isFileURL {
                    // 폴더를 끌어다 놓으면 작업 디렉터리로 추가
                    do { try store.addWorkDirectory(url, to: project.id); handled = true }
                    catch { alertMessage = error.localizedDescription }
                } else {
                    do {
                        selection = try store.addDocument(url: url.absoluteString, to: project.id)
                        handled = true
                    } catch {
                        alertMessage = error.localizedDescription
                    }
                }
            }
            return handled
        }
    }

    /// 누르면: 선택한 문서(없으면 분석이 끝난 문서 전체)로 계획 → 작업 시작 → 완료 후 종료까지 진행
    /// 메뉴: 새로 추가하는 문서도 자동 진행
    @ViewBuilder
    private func autoRunButton(_ project: Project) -> some View {
        let planning = (project.planSessions ?? []).contains { $0.autoStartWork == true && store.isRunning($0.id) }
        if store.autoBatches[project.id] != nil || planning {
            HStack(spacing: 4) {
                ProgressView().controlSize(.small)
                Text(planning ? "자동 진행 — 계획 작성 중" : "자동 진행 — 문서 분석 중").font(.caption)
            }
            .help("문서 분석 → 계획 → 작업 시작 순서로 이어집니다")
        } else {
            Menu {
                Button(selection != nil ? "선택한 문서로 자동 진행" : "분석된 문서 전체로 자동 진행") { runAuto(project) }
                Divider()
                Toggle("새로 추가하는 문서도 자동 진행", isOn: Binding(
                    get: { project.autoRun == true },
                    set: { store.setAutoRun($0, projectID: project.id) }))
            } label: {
                Label("자동 진행", systemImage: project.autoRun == true ? "bolt.fill" : "bolt")
                    .labelStyle(.titleAndIcon)
            } primaryAction: {
                runAuto(project)
            }
            .help("누르면 \(selection != nil ? "선택한 문서" : "분석된 문서 전체")로 계획 생성 → 작업 세션 시작(권한 모드 auto) → 완료 후 종료까지 진행합니다. 메뉴에서 새 문서 자동 진행을 켤 수 있습니다.")
            .disabled(project.documents.isEmpty)
        }
    }

    private func runAuto(_ project: Project) {
        let ids: [UUID]
        if let selection, project.documents.contains(where: { $0.id == selection }) {
            ids = [selection]
        } else {
            ids = project.documents.filter { $0.status == .done }.map(\.id)
        }
        do {
            let before = Set((project.planSessions ?? []).map(\.id))
            try store.runAutoNow(documentIDs: ids, in: project.id)
            // 바로 계획 단계로 넘어갔으면 그 계획 세션을 열어 진행 상황을 보여 준다.
            if let plan = store.project(project.id)?.planSessions?.first(where: { !before.contains($0.id) }) {
                selectPlan(plan.id)
            }
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private func planStartButton(_ plan: PlanSession) -> some View {
        let ready = plan.plan != nil && !store.isRunning(plan.id)
        HStack(spacing: 6) {
            Button {
                startWork = StartWorkRequest(planID: plan.id)
            } label: {
                Label("작업 세션 시작", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!ready)
        }
        .help(ready ? "이 계획으로 작업 세션을 시작합니다"
              : plan.autoStartWork == true ? "계획이 나오면 작업 세션을 바로 시작합니다"
              : "계획이 나오면 시작할 수 있습니다")
        .padding(.top, 2)
    }

    /// Dooray 문서이고, 처리·확인 중이 아닐 때만 갱신할 수 있다
    private func canCheck(_ doc: DocumentItem) -> Bool {
        DoorayReference.parse(doc.url) != nil && !store.isRunning(doc.id) && !store.isChecking(doc.id)
            && [.done, .failed].contains(doc.status)
    }

    private func checkUpdate(_ doc: DocumentItem, _ project: Project) {
        Task {
            let r = await store.checkUpdate(doc.id, in: project.id)
            let used = (store.project(project.id)?.planSessions ?? []).contains { $0.documentIDs.contains(doc.id) }
            alertMessage = Self.singleReportText(r, title: doc.title, usedInPlan: used)
        }
    }

    static func singleReportText(_ r: ProjectStore.CheckReport, title: String, usedInPlan: Bool = false) -> String {
        if let changed = r.changed.first {
            return usedInPlan
                ? "변경됐습니다: \(changed)\n\n새 원문을 저장했습니다 (이전 원문은 원문.이전.md). 이 문서를 쓴 계획이 있어 문서를 다시 분석한 뒤 계획을 새로 만듭니다."
                : "변경됐습니다: \(changed)\n\n새 원문을 저장했습니다 (이전 원문은 원문.이전.md). 문서를 열어 '다시 분석'을 누르면 바뀐 원문으로 분석합니다."
        }
        if let failed = r.failed.first { return "확인하지 못했습니다.\n\(failed)" }
        if r.unchanged > 0 { return "변경 없음 — \(title)" }
        return "갱신할 수 없는 문서입니다 (처리 중이거나 Dooray 문서가 아님)."
    }

    static func reportText(_ r: ProjectStore.CheckReport) -> String {
        var lines: [String] = []
        if r.changed.isEmpty {
            lines.append("변경된 문서가 없습니다. (확인 \(r.unchanged)개)")
        } else {
            lines.append("변경된 문서 \(r.changed.count)개:")
            lines += r.changed.map { "• \($0)" }
            lines.append("\n문서를 열어 '다시 분석'을 누르면 바뀐 원문으로 분석합니다.")
        }
        if !r.failed.isEmpty {
            lines.append("\n확인 실패 \(r.failed.count)개:")
            lines += r.failed.map { "• \($0)" }
        }
        if r.skipped > 0 { lines.append("\n(처리 중이거나 Dooray 문서가 아니어서 건너뜀: \(r.skipped)개)") }
        return lines.joined(separator: "\n")
    }

    // MARK: - 작업 세션

    /// 실행 중인 세션을 먼저, 그다음 최근 순
    private func sortedSessions(_ sessions: [WorkSession]) -> [WorkSession] {
        sessions.sorted { a, b in
            let la = monitor.live[a.id] != nil, lb = monitor.live[b.id] != nil
            return la != lb ? la : a.startedAt > b.startedAt
        }
    }

    /// 한 번 클릭: 대화 내용을 상세 영역에 보여 주고, 터미널이 떠 있으면 앞으로 가져온다.
    /// 변경 파일·리뷰를 보여 줄 세션: 선택한 세션 → 보고 있는 변경/리뷰의 세션 → 가장 최근 세션
    private func focusSession(_ project: Project) -> WorkSession? {
        let sessions = project.workSessions ?? []
        let id = selectedSession ?? changeSelection?.sessionID
        return sessions.first { $0.id == id } ?? sessions.max { $0.startedAt < $1.startedAt }
    }

    private func deleteDocument(_ doc: DocumentItem, _ project: Project) {
        if selection == doc.id { selection = nil }
        do { try store.deleteDocument(doc.id, from: project.id) }
        catch { alertMessage = "문서 폴더를 휴지통으로 옮기지 못했습니다: \(error.localizedDescription)" }
        deletingDoc = nil
    }

    /// 빈 문서를 만들고 문서 상세에서 바로 편집
    private func createBlank(_ project: Project) {
        do {
            let id = try store.createBlankDocument(in: project.id)
            selectDocument(id)
            store.editRequest = id
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    /// 직접 작성한 문서를 문서 상세에서 편집
    private func edit(_ doc: DocumentItem) {
        selectDocument(doc.id)
        store.editRequest = doc.id
    }

    /// 작업 세션 패널의 접힘 상태 (바뀌면 행을 새로 만든다)
    private func sessionsLayoutKey(_ sessions: [WorkSession], focusID: String?) -> String {
        let cards = sessions.map { s in (expandedSessions[s.id] ?? (s.id == focusID)) ? "1" : "0" }.joined()
        return "sessions-\(filesExpanded)-\(cards)"
    }

    /// 이 프로젝트에서 만든 세션 중 위의 작업 세션 목록에 없는 것 (열린 세션 먼저, 최근 순).
    /// 작업 디렉터리에서 직접 연 세션은 넣지 않는다.
    private func relatedSessions(_ project: Project) -> [SessionSummary] {
        let shown = Set((project.workSessions ?? []).map(\.id))
        return store.createdSessions(of: project, in: sessionStore.sessions, startedIDs: startedIDs).filter { s in
            !shown.contains(s.sessionId) && (search.isEmpty || s.displayTitle.localizedCaseInsensitiveContains(search))
        }
    }

    private func selectRelated(_ id: SessionSummary.ID) {
        archiveSelection = nil
        selection = nil
        selectedSession = nil
        selectedPlan = nil
        changeSelection = nil
        relatedSession = id
    }

    private func selectDocument(_ id: UUID) {
        archiveSelection = nil
        relatedSession = nil
        selectedSession = nil
        selectedPlan = nil
        changeSelection = nil
        selection = id
    }

    private func selectPlan(_ id: UUID) {
        archiveSelection = nil
        relatedSession = nil
        selection = nil
        selectedSession = nil
        changeSelection = nil
        selectedPlan = id
    }

    @ViewBuilder
    private func planMenu(_ plan: PlanSession, _ project: Project) -> some View {
        Button("이 계획으로 작업 시작…") { startWork = StartWorkRequest(planID: plan.id) }
            .disabled(plan.plan == nil || store.isRunning(plan.id))
        Button("같은 문서로 계획 다시 생성…") { startPlan = PlanRequest(documentIDs: Set(plan.documentIDs)) }
        Divider()
        Button("계획 파일 열기") {
            NSWorkspace.shared.open(store.planFolderURL(of: plan, in: project).appendingPathComponent(PlanSession.planFile))
        }
        .disabled(plan.plan == nil)
        Button("Finder 에서 열기") { store.revealInFinder(store.planFolderURL(of: plan, in: project)) }
        Divider()
        Button("목록에서 제거 (파일은 유지)", role: .destructive) {
            if selectedPlan == plan.id { selectedPlan = nil }
            store.removePlan(plan.id, from: project.id)
        }
    }

    private func selectSession(_ session: WorkSession) {
        archiveSelection = nil
        relatedSession = nil
        selection = nil
        selectedPlan = nil
        changeSelection = nil
        selectedSession = session.id
        // 작업 중이라 숨긴 터미널은 띄우지 않는다 (보려면 "이동")
        if let live = monitor.live[session.id], !monitor.hidden.contains(session.id) {
            try? ClaudeSessionMonitor.focusTerminal(pid: live.pid)
            // 터미널이 앞으로 오므로, 앱 창은 그 뒤에서 대화 내용을 보여 준다.
        }
    }

    private func openSession(_ session: WorkSession, _ project: Project) {
        do {
            if let live = monitor.live[session.id] {
                try ClaudeSessionMonitor.focusTerminal(pid: live.pid)
                monitor.markShown(session.id)
            } else {
                store.clearWorkSessionCompletion(session.id)
                try WorkLauncher.resume(sessionID: session.id,
                                        workDirectory: URL(fileURLWithPath: session.workDirectory, isDirectory: true),
                                        runFolder: URL(fileURLWithPath: session.runFolder, isDirectory: true),
                                        addDirectory: project.directory)
            }
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private func sessionMenu(_ session: WorkSession, _ project: Project) -> some View {
        if monitor.live[session.id] != nil {
            Button("터미널로 이동") { openSession(session, project) }
            Button("세션 종료") { monitor.terminate(session.id) }
        } else {
            Button("이어서 열기 (claude --resume)") { openSession(session, project) }
        }
        Button("작업 지시 열기") {
            NSWorkspace.shared.open(URL(fileURLWithPath: session.runFolder).appendingPathComponent(WorkLauncher.promptFile))
        }
        Button("작업 디렉터리를 Finder 에서 열기") { store.revealInFinder(URL(fileURLWithPath: session.workDirectory)) }
        Button("세션 ID 복사") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(session.id, forType: .string)
        }
        Divider()
        Button("작업 보관…", systemImage: "archivebox") { archiving = session }
            .disabled(!store.canArchive(session))
            .help(store.canArchive(session) ? "작업과 그 계획·문서를 '지난 문서'로 옮깁니다"
                                            : "리뷰를 통과했거나 커밋한 작업만 보관할 수 있습니다")
        Button("목록에서 제거 (세션 기록은 유지)", role: .destructive) {
            store.removeWorkSession(session.id, from: project.id)
        }
        .disabled(monitor.live[session.id] != nil)
    }

    private func addDirectory(_ project: Project) {
        guard let url = chooseDirectory() else { return }
        do { try store.addWorkDirectory(url, to: project.id) }
        catch { alertMessage = error.localizedDescription }
    }

    @ViewBuilder
    private func menu(_ doc: DocumentItem, _ project: Project) -> some View {
        Button("이 문서로 계획 생성…") { startPlan = PlanRequest(documentIDs: [doc.id]) }
        Button("계획 없이 바로 작업 시작…") { startWork = StartWorkRequest(documentIDs: [doc.id]) }
        Divider()
        if doc.isWritten {
            Button("편집") { edit(doc) }
                .disabled(store.isRunning(doc.id))
        } else {
            Button("갱신 (변경 확인)") { checkUpdate(doc, project) }
                .disabled(!canCheck(doc))
            Button("원문 다시 가져오기") { store.refetch(doc.id, in: project.id) }
                .disabled(store.isRunning(doc.id))
        }
        Button("다시 분석") { store.reanalyze(doc.id, in: project.id) }
            .disabled(store.isRunning(doc.id))
        Divider()
        Button("Finder 에서 열기") { store.revealInFinder(store.folderURL(of: doc, in: project)) }
        if let url = URL(string: doc.url) { Link("Dooray 에서 열기", destination: url) }
        Divider()
        Button("삭제…", role: .destructive) { deletingDoc = doc }
    }
}

struct WorkDirectoryRow: View {
    let directory: URL

    var body: some View {
        let exists = FileManager.default.fileExists(atPath: directory.path)
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: exists ? "chevron.left.forwardslash.chevron.right" : "exclamationmark.triangle")
                .foregroundStyle(exists ? Color.secondary : Color.orange)
                .frame(width: 18)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(directory.lastPathComponent).font(.body.weight(.medium)).lineLimit(1)
                    if let branch = WorkLauncher.gitBranch(of: directory) {
                        Label(branch, systemImage: "arrow.triangle.branch")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Text(exists ? abbreviatePath(directory.path) : "폴더가 없습니다: \(abbreviatePath(directory.path))")
                    .font(.caption2).foregroundStyle(exists ? Color.secondary : Color.orange)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.vertical, 2)
    }
}

struct DocumentRow: View {
    let doc: DocumentItem
    let running: Bool
    let progress: String?

    var body: some View {
        let kind = DocumentKind(url: doc.url)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(doc.title).font(.body.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                if doc.changedAt != nil && !running {
                    Text("변경됨")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Color.blue.opacity(0.25)))
                        .help(doc.changeSummary ?? "")
                }
                statusBadge
            }
            Text(running ? (progress ?? "처리 중…") : (doc.preview.isEmpty ? doc.sourceLabel : doc.preview))
                .font(.caption)
                .foregroundStyle(doc.status == .failed && !running ? .red : .secondary)
                .lineLimit(2)
            HStack(spacing: 6) {
                Image(systemName: kind.icon)
                Text(kind.label)
                Spacer()
                Text(doc.updatedAt.koRelative)
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if running {
            ProgressView().controlSize(.mini)
        } else {
            switch doc.status {
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .fetching, .analyzing: Image(systemName: "pause.circle").foregroundStyle(.secondary)
            }
        }
    }
}

struct AddDocumentSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    var onAdd: (UUID) -> Void
    @State private var text = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Dooray 문서 추가").font(.headline)
            Text("위키 페이지나 프로젝트 업무 URL 을 붙여 넣으세요. 여러 개는 줄바꿈으로 구분합니다.")
                .font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body.monospaced())
                .frame(height: 90)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("추가하고 분석", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(urls.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            // 클립보드에 Dooray URL 이 있으면 미리 채운다.
            if let clip = NSPasteboard.general.string(forType: .string), clip.contains("dooray") {
                text = clip
            }
        }
    }

    private var urls: [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func add() {
        var errors: [String] = []
        var last: UUID?
        for url in urls {
            do { last = try store.addDocument(url: url, to: projectID) }
            catch { errors.append("\(url): \(error.localizedDescription)") }
        }
        if let last { onAdd(last) }
        if errors.isEmpty { dismiss() } else { error = errors.joined(separator: "\n") }
    }
}


/// 관련 세션 한 줄.
struct RelatedSessionRow: View {
    let session: SessionSummary
    let live: LiveSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if let live { StatusBadge(live: live) }
                Text(session.displayTitle)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if live != nil { LevelBadge(level: .of(live)) }
                SourceBadge(source: session.source)
            }
            HStack(spacing: 6) {
                Label(session.projectName, systemImage: "folder")
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(session.modifiedAt.koRelative)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}
