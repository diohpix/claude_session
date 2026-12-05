import AppKit
import SwiftUI

/// "계획 생성" 시트: 관련 문서를 고르고 (선택) 요청 사항을 적어 계획 세션을 만든다.
struct StartPlanSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var hub: MCPHub
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    var initialDocumentIDs: Set<UUID>?
    var onStart: (UUID) -> Void

    @State private var selectedDocs: Set<UUID> = []
    @State private var selectedDirs: Set<String> = []
    @State private var request = ""
    @State private var error: String?
    /// 계획이 나오면 검토 없이 바로 작업 세션 시작 (권한 모드 auto)
    @AppStorage("planSheetStartWork") private var startWorkAfter = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("계획 생성").font(.headline)
            Text("선택한 문서들의 원문·분석과 작업 디렉터리의 코드를 Claude 가 함께 보고 작업 계획을 만듭니다. 코드는 읽기만 합니다 (Read · Grep · Glob). 계획은 계획 세션에 표시되고 `<프로젝트>/계획/<날짜_시각>/계획.md` 에 저장됩니다.")
                .font(.caption).foregroundStyle(.secondary)
            if let project = store.project(projectID) {
                HStack {
                    Text("관련 문서 \(selectedDocs.count)/\(project.documents.count)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(selectedDocs.count == project.documents.count ? "모두 해제" : "모두 선택") {
                        selectedDocs = selectedDocs.count == project.documents.count ? [] : Set(project.documents.map(\.id))
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderless)
                }
                List(project.documents) { doc in
                    Toggle(isOn: Binding(
                        get: { selectedDocs.contains(doc.id) },
                        set: { on in if on { selectedDocs.insert(doc.id) } else { selectedDocs.remove(doc.id) } }
                    )) {
                        HStack {
                            Text(doc.title).lineLimit(1)
                            Spacer()
                            if doc.status != .done {
                                Text(doc.status == .failed ? "실패" : "처리 중").font(.caption2).foregroundStyle(.orange)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                .listStyle(.bordered)
                .frame(height: 200)

                directoryPicker(project)

                Text("요청 사항 (선택)").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $request)
                    .font(.callout)
                    .frame(height: 70)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                if let busy = store.busyWorkSession(in: project) {
                    Label("작업 세션 '\(busy.title)' 이 진행 중이라 새 계획을 만들 수 없습니다. 작업이 끝나거나 종료한 뒤 다시 시도하세요.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                } else if !(project.planSessions ?? []).isEmpty || !(project.workSessions ?? []).isEmpty {
                    let works = project.workSessions?.count ?? 0
                    Label("프로젝트의 계획은 하나입니다. 지금 계획"
                          + (works > 0 ? "과 작업 세션 \(works)개" : "")
                          + "를 목록에서 비우고 새로 시작합니다 (파일과 코드 변경은 그대로 남습니다).",
                          systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
                HStack {
                    Toggle("계획이 나오면 바로 작업 시작 (권한 모드 auto)", isOn: $startWorkAfter)
                        .toggleStyle(.checkbox)
                        .help("끄면 계획을 확인한 뒤 '이 계획으로 작업 시작' 으로 직접 시작합니다")
                    Spacer()
                    Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("계획 생성") { start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(selectedDocs.isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            guard let project = store.project(projectID) else { return }
            selectedDocs = initialDocumentIDs ?? Set(project.documents.filter { $0.status == .done }.map(\.id))
            selectedDirs = Set(project.workDirectories.map(\.path))
        }
    }

    @ViewBuilder
    private func directoryPicker(_ project: Project) -> some View {
        Text("함께 볼 코드 (작업 디렉터리)").font(.caption).foregroundStyle(.secondary)
        if project.workDirectories.isEmpty {
            HStack {
                Text("작업 디렉터리가 없어 문서만 보고 계획을 세웁니다.").font(.callout).foregroundStyle(.orange)
                Button("디렉터리 추가…") {
                    guard let url = chooseDirectory() else { return }
                    do {
                        try store.addWorkDirectory(url, to: project.id)
                        selectedDirs.insert(url.path)
                    } catch { self.error = error.localizedDescription }
                }
                .controlSize(.small)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(project.workDirectories, id: \.path) { dir in
                    Toggle(isOn: Binding(
                        get: { selectedDirs.contains(dir.path) },
                        set: { on in if on { selectedDirs.insert(dir.path) } else { selectedDirs.remove(dir.path) } }
                    )) {
                        Text("\(dir.lastPathComponent)  ").fontWeight(.medium)
                            + Text(abbreviatePath(dir.path)).foregroundStyle(.secondary)
                    }
                    .toggleStyle(.checkbox)
                    .lineLimit(1)
                }
            }
            if ClaudeRunner.backend == .api {
                Text("Anthropic API 방식에서는 코드를 읽지 못합니다 (Claude Code CLI 방식에서만 가능).")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func start() {
        guard let project = store.project(projectID) else { return }
        // 목록 순서를 유지
        let ids = project.documents.map(\.id).filter { selectedDocs.contains($0) }
        let dirs = project.workDirectories.filter { selectedDirs.contains($0.path) }
        do {
            let id = try store.startPlan(documentIDs: ids, workDirectories: dirs, request: request,
                                         in: projectID, hub: hub, autoStartWork: startWorkAfter)
            onStart(id)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// 문서 목록의 "계획 세션" 행
struct PlanSessionRow: View {
    let plan: PlanSession
    let running: Bool
    let progress: String?
    var isSelected = false
    var select: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Group {
                if running {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: plan.status == .failed ? "exclamationmark.triangle.fill" : "list.bullet.clipboard")
                        .foregroundStyle(plan.status == .failed ? Color.orange : Color.secondary)
                }
            }
            .frame(width: 16)
            .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(plan.title).font(.body.weight(.medium)).lineLimit(1)
                Text(subtitle).font(.caption).lineLimit(2)
                    .foregroundStyle(plan.status == .failed && !running ? .red : .secondary)
                HStack(spacing: 6) {
                    Text("문서 \(plan.documentIDs.count)개")
                    Spacer()
                    Text(plan.updatedAt.koRelative)
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .groupCard(selected: isSelected)
        .onTapGesture(perform: select)
    }

    private var subtitle: String {
        if running { return progress ?? "계획 작성 중…" }
        if plan.status == .failed { return plan.errorMessage ?? "실패" }
        return plan.plan.map(Self.firstLine) ?? "계획 없음"
    }

    /// 계획의 첫 제목 줄 (예: "작업 계획: …")
    static func firstLine(_ text: String) -> String {
        // 본문 앞에 안내 문구가 붙는 경우가 있어 첫 번째 제목 줄을 우선한다
        if let heading = text.split(separator: "\n").first(where: { $0.hasPrefix("#") }) {
            return heading.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespaces))
        }
        return text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespaces)) }
            .first { !$0.isEmpty } ?? ""
    }
}

/// 계획 세션 상세: 계획/대화 + 이어서 질문 + 이 계획으로 작업 시작
struct PlanDetailView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var hub: MCPHub
    let projectID: UUID
    let planID: UUID
    var onRemoved: () -> Void

    enum Tab: String, CaseIterable { case plan = "계획", conversation = "대화" }
    @State private var tab: Tab = .plan
    @State private var question = ""
    @State private var startWork: StartWorkRequest?

    var body: some View {
        if let project = store.project(projectID),
           let plan = project.planSessions?.first(where: { $0.id == planID }) {
            let running = store.isRunning(plan.id)
            VStack(spacing: 0) {
                header(plan, project, running: running)
                Divider()
                switch tab {
                case .plan:
                    if let text = plan.plan {
                        MarkdownDocumentView(markdown: text).id("\(plan.id)-\(text.hashValue)")
                    } else if running {
                        ProgressView(store.progress[plan.id] ?? "계획 작성 중…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("계획이 없습니다", systemImage: "list.bullet.clipboard",
                                               description: Text(plan.errorMessage ?? ""))
                    }
                case .conversation:
                    MessagesView(messages: plan.conversation.messages).id(plan.id)
                }
                if running {
                    Divider()
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(store.progress[plan.id] ?? "처리 중…").foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Button("취소") { store.cancel(plan.id) }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                }
                Divider()
                composer(plan, project, running: running)
            }
            .sheet(item: $startWork) { request in
                StartWorkSheet(projectID: project.id, request: request)
            }
            // 이어서 질문하면 답이 보이도록 대화 탭으로
            .onChange(of: plan.conversation.messages.count) { _, count in
                if count > 2 { tab = .conversation }
            }
        } else {
            ContentUnavailableView("계획 세션을 선택하세요", systemImage: "list.bullet.clipboard")
        }
    }

    private func header(_ plan: PlanSession, _ project: Project, running: Bool) -> some View {
        let folder = store.planFolderURL(of: plan, in: project)
        let docs = project.documents.filter { plan.documentIDs.contains($0.id) }
        let lastAnswer = plan.conversation.messages.last(where: { $0.role == .assistant })?.text
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Image(systemName: "list.bullet.clipboard").font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(plan.title).font(.title2.bold()).lineLimit(2).textSelection(.enabled)
                    Text("계획 세션 · \(plan.createdAt.koShort)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 4) {
                    Button { store.revealInFinder(folder) } label: { Image(systemName: "folder") }
                        .help("계획 폴더를 Finder 에서 열기")
                    Button(role: .destructive) {
                        store.removePlan(plan.id, from: project.id)
                        onRemoved()
                    } label: { Image(systemName: "trash") }
                        .help("목록에서 제거 (파일은 유지)")
                    Button {
                        startWork = StartWorkRequest(planID: plan.id)
                    } label: {
                        Label("이 계획으로 작업 시작", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(running || plan.plan == nil)
                }
                .buttonStyle(.bordered)
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(docs) { doc in
                    HStack(spacing: 4) {
                        Image(systemName: DocumentKind(url: doc.url).icon)
                        Text(doc.title).lineLimit(1)
                    }
                }
                ForEach(plan.workDirectories ?? [], id: \.self) { path in
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                        Text(abbreviatePath(path)).lineLimit(1).truncationMode(.middle)
                    }
                }
                if !plan.request.isEmpty {
                    Text("요청 사항: \(plan.request)").lineLimit(2)
                }
                HStack(spacing: 4) {
                    Image(systemName: "doc.text")
                    Text(abbreviatePath(folder.appendingPathComponent(PlanSession.planFile).path))
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            HStack {
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
                Spacer()
                if let lastAnswer, lastAnswer != plan.plan, !running {
                    Button("마지막 답변을 계획으로 저장") {
                        store.adoptLastAnswerAsPlan(plan.id, in: project.id)
                        tab = .plan
                    }
                    .controlSize(.small)
                    .help("계획을 수정해 달라고 한 답변을 계획.md 로 저장합니다")
                }
            }
        }
        .padding(16)
    }

    private func composer(_ plan: PlanSession, _ project: Project, running: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(plan.plan != nil ? "계획에 대해 묻거나 수정 요청… (⌘↩)" : "계획이 만들어지면 질문할 수 있습니다",
                      text: $question, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
            Button {
                store.askPlan(question, plan: plan.id, in: project.id, hub: hub)
                question = ""
            } label: {
                Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(running || !plan.conversation.canContinue
                      || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(12)
    }
}
