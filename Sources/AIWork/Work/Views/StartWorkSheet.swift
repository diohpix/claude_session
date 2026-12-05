import SwiftUI

/// 시트를 열 때 미리 선택할 값.
struct StartWorkRequest: Identifiable {
    let id = UUID()
    var documentIDs: Set<UUID>?
    var directoryPath: String?
    /// 계획 세션에서 시작하면 그 계획으로 작업 지시를 만든다.
    var planID: UUID?
}

/// 프로젝트 단위 "작업 시작" 시트:
/// 포함할 문서 선택 + 작업 디렉터리 선택 + 작업 지시 편집 → 터미널에서 claude 시작
struct StartWorkSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    let projectID: UUID
    let request: StartWorkRequest

    @State private var selectedDocs: Set<UUID> = []
    @State private var directoryPath = ""
    @State private var prompt = ""
    @State private var generatedPrompt = ""
    @State private var error: String?

    /// 사용자가 지시문을 직접 고쳤는지 (고쳤으면 문서 선택을 바꿔도 덮어쓰지 않음)
    private var edited: Bool { prompt != generatedPrompt }

    private func plan(in project: Project) -> PlanSession? {
        request.planID.flatMap { id in project.planSessions?.first { $0.id == id } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let project = store.project(projectID) {
                if let plan = plan(in: project) {
                    Label("작업 시작 — 계획: \(plan.title)", systemImage: "list.bullet.clipboard").font(.headline)
                } else {
                    Text("작업 시작").font(.headline)
                }
                HStack(alignment: .top, spacing: 16) {
                    documentPicker(project).frame(width: 260)
                    VStack(alignment: .leading, spacing: 10) {
                        directoryPicker(project)
                        HStack {
                            Text("작업 지시 (claude 에 첫 메시지로 전달됩니다)").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if edited {
                                Button("선택한 문서로 다시 만들기") { regenerate(project) }
                                    .controlSize(.small)
                            }
                        }
                        TextEditor(text: $prompt)
                            .font(.callout.monospaced())
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                    }
                }
                .frame(height: 440)

                Text("\(WorkLauncher.terminal.label)에서 작업 디렉터리로 이동해 `claude --add-dir <프로젝트 폴더>` 로 시작합니다. 선택한 문서의 원문·분석 파일을 claude 가 읽을 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("터미널에서 시작") { start(project) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(directoryPath.isEmpty || (selectedDocs.isEmpty && request.planID == nil)
                                  || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 900)
        .onAppear(perform: setup)
        .onChange(of: selectedDocs) {
            guard let project = store.project(projectID), !edited else { return }
            regenerate(project)
        }
    }

    // MARK: - 문서 선택

    private func documentPicker(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("포함할 문서 \(selectedDocs.count)/\(project.documents.count)").font(.caption).foregroundStyle(.secondary)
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
                    VStack(alignment: .leading, spacing: 1) {
                        Text(doc.title).lineLimit(1)
                        Text(statusText(doc)).font(.caption2)
                            .foregroundStyle(doc.status == .done ? Color.secondary : Color.orange)
                    }
                }
                .toggleStyle(.checkbox)
            }
            .listStyle(.bordered)
        }
    }

    private func statusText(_ doc: DocumentItem) -> String {
        let kind = DocumentKind(url: doc.url).label
        switch doc.status {
        case .done: return doc.changedAt != nil ? "\(kind) · 분석 완료 (원문 변경됨)" : "\(kind) · 분석 완료"
        case .failed: return "\(kind) · 실패 — 원문이 없을 수 있음"
        case .fetching, .analyzing: return "\(kind) · 처리 중"
        }
    }

    // MARK: - 디렉터리 선택

    @ViewBuilder
    private func directoryPicker(_ project: Project) -> some View {
        if project.workDirectories.isEmpty {
            HStack {
                Text("프로젝트에 작업 디렉터리가 없습니다.").foregroundStyle(.secondary)
                Button("디렉터리 추가…") { addDirectory(project) }
            }
        } else {
            HStack {
                Picker("작업 디렉터리", selection: $directoryPath) {
                    ForEach(project.workDirectories, id: \.path) { dir in
                        Text(dirLabel(dir)).tag(dir.path)
                    }
                }
                Button("추가…") { addDirectory(project) }
            }
        }
    }

    private func dirLabel(_ dir: URL) -> String {
        let branch = WorkLauncher.gitBranch(of: dir).map { "  ⎇ \($0)" } ?? ""
        return "\(dir.lastPathComponent) — \(abbreviatePath(dir.path))\(branch)"
    }

    private func addDirectory(_ project: Project) {
        guard let url = chooseDirectory() else { return }
        do {
            try store.addWorkDirectory(url, to: project.id)
            directoryPath = url.path
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - 동작

    private func setup() {
        guard let project = store.project(projectID) else { return }
        selectedDocs = request.documentIDs
            ?? plan(in: project).map { Set($0.documentIDs) }
            ?? Set(project.documents.filter { $0.status == .done }.map(\.id))
        let planDir = plan(in: project)?.workDirectories?.first { path in project.workDirectories.contains { $0.path == path } }
        directoryPath = request.directoryPath ?? planDir ?? project.workDirectories.first?.path ?? ""
        regenerate(project)
    }

    private func regenerate(_ project: Project) {
        // 목록 순서를 유지
        let docs = project.documents.filter { selectedDocs.contains($0.id) }
        if let plan = plan(in: project) {
            let planFile = store.planFolderURL(of: plan, in: project).appendingPathComponent(PlanSession.planFile)
            generatedPrompt = WorkLauncher.planPrompt(project: project, plan: plan, planFile: planFile, docs: docs) {
                store.folderURL(of: $0, in: project)
            }
        } else {
            generatedPrompt = docs.isEmpty ? "" : WorkLauncher.defaultPrompt(project: project, docs: docs) {
                store.folderURL(of: $0, in: project)
            }
        }
        prompt = generatedPrompt
    }

    private func start(_ project: Project) {
        do {
            let sessionID = UUID().uuidString.lowercased()
            let runFolder = WorkLauncher.newRunFolder(in: project)
            try WorkLauncher.start(prompt: prompt,
                                   sessionID: sessionID,
                                   workDirectory: URL(fileURLWithPath: directoryPath, isDirectory: true),
                                   runFolder: runFolder,
                                   addDirectory: project.directory)
            let docs = project.documents.filter { selectedDocs.contains($0.id) }
            let plan = plan(in: project)
            let title = plan?.title
                ?? (docs.first?.title ?? "작업") + (docs.count > 1 ? " 외 \(docs.count - 1)개" : "")
            store.addWorkSession(WorkSession(id: sessionID, title: title, workDirectory: directoryPath,
                                             documentIDs: docs.map(\.id), runFolder: runFolder.path,
                                             planID: plan?.id),
                                 to: project.id)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

func chooseDirectory() -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.prompt = "선택"
    panel.message = "소스코드가 있는 작업 디렉터리를 선택하세요"
    return panel.runModal() == .OK ? panel.url : nil
}
