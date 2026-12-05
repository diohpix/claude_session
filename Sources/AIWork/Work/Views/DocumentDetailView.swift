import AppKit
import SwiftUI

struct DocumentDetailView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var hub: MCPHub
    let projectID: UUID?
    let docID: UUID?

    enum Tab: String, CaseIterable { case analysis = "분석", source = "원문" }
    @State private var tab: Tab = .analysis
    @State private var question = ""
    @State private var confirmDelete = false
    @State private var deleteError: String?
    @State private var checkMessage: String?
    /// 직접 작성한 문서 편집 중 (원문을 그 자리에서 고침)
    /// 편집 중인 문서 (다른 문서를 고르면 자연히 편집이 풀린다)
    @State private var editingDocID: UUID?
    private var editing: Bool { editingDocID != nil && editingDocID == docID }
    @State private var draftTitle = ""
    @State private var draftText = ""
    @State private var originalText = ""
    @State private var editError: String?
    @State private var confirmDiscard = false

    var body: some View {
        if let project = store.project(projectID),
           let doc = project.documents.first(where: { $0.id == docID }) {
            VStack(spacing: 0) {
                header(doc, project)
                if let changedAt = doc.changedAt {
                    changeBanner(doc, project, changedAt)
                }
                Divider()
                if editing {
                    editor(doc, project)
                } else {
                    switch tab {
                    case .analysis: analysis(doc, project)
                    case .source: source(doc, project)
                    }
                }
            }
            .onAppear { takeEditRequest(doc, project) }
            .onChange(of: store.editRequest) { takeEditRequest(doc, project) }
        } else {
            ContentUnavailableView("문서를 선택하세요", systemImage: "doc.text.magnifyingglass")
        }
    }

    // MARK: - Header

    private func header(_ doc: DocumentItem, _ project: Project) -> some View {
        let kind = DocumentKind(url: doc.url)
        let running = store.isRunning(doc.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Image(systemName: kind.icon).font(.title2).foregroundStyle(.secondary)
                if editing {
                    TextField("제목 (비우면 첫 줄)", text: $draftTitle)
                        .textFieldStyle(.plain)
                        .font(.title2.bold())
                } else {
                    Text(doc.title).font(.title2.bold()).lineLimit(2).textSelection(.enabled)
                }
                Spacer()
                HStack(spacing: 4) {
                    Button { copyAnalysis(doc) } label: { Image(systemName: "doc.on.doc") }
                        .help("분석 결과 복사")
                        .disabled(doc.conversation.messages.isEmpty)
                    Button { store.revealInFinder(store.folderURL(of: doc, in: project)) } label: { Image(systemName: "folder") }
                        .help("Finder 에서 열기")
                    if doc.isWritten && !editing {
                        Button { beginEdit(doc, project) } label: { Image(systemName: "square.and.pencil") }
                            .help("편집 (저장하면 다시 분석)")
                            .disabled(running)
                    }
                    Menu {
                        if !doc.isWritten {
                        Button("갱신 (변경 확인)") {
                            Task {
                                let r = await store.checkUpdate(doc.id, in: project.id, hub: hub)
                                let used = (project.planSessions ?? []).contains { $0.documentIDs.contains(doc.id) }
                                checkMessage = DocumentListView.singleReportText(r, title: doc.title, usedInPlan: used)
                            }
                        }
                        .disabled(DoorayReference.parse(doc.url) == nil || store.isChecking(doc.id))
                        Button("원문 다시 가져오기") { store.refetch(doc.id, in: project.id, hub: hub) }
                        }
                        Button("다시 분석") { store.reanalyze(doc.id, in: project.id, hub: hub) }
                    } label: { Image(systemName: "arrow.clockwise") }
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .disabled(running)
                        .help("갱신 / 다시 가져오기 / 다시 분석")
                    Button(role: .destructive) { confirmDelete = true } label: { Image(systemName: "trash") }
                        .help("문서 삭제 (문서 폴더는 휴지통으로)")
                        .confirmationDialog("문서를 삭제할까요?", isPresented: $confirmDelete) {
                            Button("삭제", role: .destructive) {
                                do { try store.deleteDocument(doc.id, from: project.id) }
                                catch { deleteError = "문서 폴더를 휴지통으로 옮기지 못했습니다: \(error.localizedDescription)" }
                            }
                            Button("취소", role: .cancel) {}
                        } message: {
                            Text("\(doc.title)\n\n목록에서 빼고 원문·분석·대화 파일이 있는 문서 폴더를 휴지통으로 옮깁니다. 계획·작업 세션 기록은 남습니다.")
                        }
                        .alert("갱신", isPresented: Binding(get: { checkMessage != nil }, set: { if !$0 { checkMessage = nil } })) {
                            Button("확인") { checkMessage = nil }
                        } message: { Text(checkMessage ?? "") }
                        .alert("삭제 실패", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
                            Button("확인") { deleteError = nil }
                        } message: { Text(deleteError ?? "") }
                }
                .buttonStyle(.bordered)
            }
            VStack(alignment: .leading, spacing: 4) {
                if let url = URL(string: doc.url) {
                    HStack(spacing: 4) {
                        Image(systemName: "link")
                        Link(destination: url) {
                            Text(doc.url).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                HStack(spacing: 14) {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                        Text(abbreviatePath(store.folderURL(of: doc, in: project).path))
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .layoutPriority(-1)
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                        Text(doc.createdAt.koShort).lineLimit(1).fixedSize()
                    }
                    HStack(spacing: 4) {
                        Image(systemName: DocumentKind(url: doc.url).icon)
                        Text(DocumentKind(url: doc.url).label).fixedSize()
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !editing {
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
            }
        }
        .padding(16)
    }

    private func changeBanner(_ doc: DocumentItem, _ project: Project, _ changedAt: Date) -> some View {
        let previous = store.folderURL(of: doc, in: project).appendingPathComponent(DocumentItem.previousSourceFile)
        return HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Dooray 원문이 변경됐습니다").font(.callout.bold())
                Text("\(doc.changeSummary ?? "") · \(changedAt.koRelative) 확인 · 아래 분석은 이전 원문 기준입니다")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if FileManager.default.fileExists(atPath: previous.path) {
                Button("이전 원문") { NSWorkspace.shared.open(previous) }
            }
            Button("다시 분석") { store.reanalyze(doc.id, in: project.id, hub: hub) }
                .buttonStyle(.borderedProminent)
                .disabled(store.isRunning(doc.id))
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Color.blue.opacity(0.10))
    }

    // MARK: - 분석 탭

    private func analysis(_ doc: DocumentItem, _ project: Project) -> some View {
        let running = store.isRunning(doc.id)
        var messages = doc.conversation.messages
        if messages.isEmpty, !running, let error = doc.errorMessage {
            messages = [ChatMessage(id: doc.id, role: .error, text: error, date: doc.updatedAt)]
        }
        return VStack(spacing: 0) {
            if messages.isEmpty && !running {
                ContentUnavailableView("분석 내용이 없습니다", systemImage: "text.bubble")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MessagesView(messages: messages)
                    .id(doc.id)
            }
            if running {
                Divider()
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(store.progress[doc.id] ?? "처리 중…").foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("취소") { store.cancel(doc.id) }
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            Divider()
            composer(doc, project, running: running)
        }
    }

    private func composer(_ doc: DocumentItem, _ project: Project, running: Bool) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(doc.status == .done ? "이 문서에 대해 더 물어보기… (⌘↩)" : "분석이 끝나면 질문할 수 있습니다",
                      text: $question, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
            Button {
                store.ask(question, doc: doc.id, in: project.id, hub: hub)
                question = ""
            } label: {
                Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(running || doc.status != .done || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(12)
    }

    // MARK: - 원문 탭

    private func source(_ doc: DocumentItem, _ project: Project) -> some View {
        Group {
            if let text = store.sourceText(of: doc, in: project) {
                MarkdownDocumentView(markdown: text)
                    .id(doc.id)
            } else {
                Text(store.isRunning(doc.id) ? "가져오는 중…" : "원문이 없습니다.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - 편집 (직접 작성한 문서)

    private func takeEditRequest(_ doc: DocumentItem, _ project: Project) {
        guard store.editRequest == doc.id else { return }
        store.editRequest = nil
        if !editing { beginEdit(doc, project) }
    }

    private func beginEdit(_ doc: DocumentItem, _ project: Project) {
        guard doc.isWritten, !store.isRunning(doc.id) else { return }
        draftTitle = doc.title == ProjectStore.blankDocumentTitle ? "" : doc.title
        draftText = (store.sourceText(of: doc, in: project) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        originalText = draftText
        editError = nil
        editingDocID = doc.id
    }

    private func editor(_ doc: DocumentItem, _ project: Project) -> some View {
        let changed = draftText.trimmingCharacters(in: .whitespacesAndNewlines) != originalText
        return VStack(spacing: 0) {
            TextEditor(text: $draftText)
                .font(.body.monospaced())
                .scrollContentBackground(.hidden)
                .padding(12)
                .background(Color(nsColor: .textBackgroundColor))
            Divider()
            HStack(spacing: 8) {
                if let editError {
                    Text(editError).font(.caption).foregroundStyle(.red).lineLimit(2)
                } else {
                    Text(changed
                         ? ((project.planSessions ?? []).contains { $0.documentIDs.contains(doc.id) }
                            ? "저장하면 다시 분석하고, 이 문서를 쓴 계획도 다시 만듭니다."
                            : "저장하면 Claude 가 다시 분석합니다.")
                         : "마크다운으로 적으세요. 요구 사항·메모·작업 내용 등")
                        .font(.caption).foregroundStyle(changed ? .orange : .secondary)
                }
                Spacer()
                Button("취소") {
                    if changed { confirmDiscard = true } else { editingDocID = nil }
                }
                .keyboardShortcut(.cancelAction)
                .confirmationDialog("고친 내용을 버릴까요?", isPresented: $confirmDiscard) {
                    Button("버리기", role: .destructive) { editingDocID = nil }
                    Button("계속 편집", role: .cancel) {}
                }
                Button("저장") { saveEdit(doc, project) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
    }

    private func saveEdit(_ doc: DocumentItem, _ project: Project) {
        do {
            try store.updateWrittenDocument(doc.id, title: draftTitle, text: draftText, in: project.id, hub: hub)
            editingDocID = nil
            tab = .analysis
        } catch {
            editError = error.localizedDescription
        }
    }

    private func copyAnalysis(_ doc: DocumentItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(doc.conversation.markdown, forType: .string)
    }
}
