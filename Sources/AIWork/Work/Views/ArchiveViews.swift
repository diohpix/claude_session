import SwiftUI

/// "지난 문서"에서 고른 항목 (보관한 작업 안의 문서·계획·작업 대화·결과·리뷰)
enum ArchiveSelection: Hashable {
    case document(archive: UUID, doc: UUID)
    case plan(archive: UUID)
    case session(archive: UUID)
    case result(archive: UUID)
    case review(archive: UUID, round: Int)

    var archiveID: UUID {
        switch self {
        case .document(let a, _), .plan(let a), .session(let a), .result(let a), .review(let a, _): return a
        }
    }
}

// MARK: - 목록

/// 보관한 작업 하나: 문서 → 계획 → 작업 대화 → 결과
struct ArchivedWorkPanel: View {
    let entry: ArchivedWork
    @Binding var selection: ArchiveSelection?

    private var outcome: WorkSession.Outcome { entry.session.outcome(reviewing: false) }

    var body: some View {
        GroupPanel(title: entry.title, icon: "archivebox", tint: .aiTint) {
            Text("보관 \(entry.archivedAt.koShort)").font(.caption).foregroundStyle(.secondary)
        } content: {
            ForEach(entry.documents) { doc in
                row(icon: DocumentKind(url: doc.url).icon, title: doc.title, subtitle: doc.preview.isEmpty ? doc.sourceLabel : doc.preview,
                    selected: selection == .document(archive: entry.id, doc: doc.id)) {
                    selection = .document(archive: entry.id, doc: doc.id)
                }
            }
            if let plan = entry.plan {
                row(icon: "list.bullet.clipboard", title: "계획",
                    subtitle: plan.plan.map(PlanSessionRow.firstLine) ?? plan.title,
                    selected: selection == .plan(archive: entry.id)) {
                    selection = .plan(archive: entry.id)
                }
            }
            row(icon: "terminal", title: "작업 대화",
                subtitle: "\(abbreviatePath(entry.session.workDirectory)) · \(entry.session.startedAt.koShort)",
                selected: selection == .session(archive: entry.id)) {
                selection = .session(archive: entry.id)
            }
            row(icon: outcome.icon, title: "결과 — \(outcome.label)",
                subtitle: entry.session.completionSummary ?? "리뷰 \(entry.session.reviews?.count ?? 0)회",
                selected: selection == .result(archive: entry.id) || isReviewSelected) {
                selection = .result(archive: entry.id)
            }
        }
        .contextMenu {
            Button("작업 기록 폴더를 Finder 에서 열기") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.session.runFolder)])
            }
            Button("작업 디렉터리를 Finder 에서 열기") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.session.workDirectory)])
            }
        }
    }

    private var isReviewSelected: Bool {
        if case .review(let a, _) = selection { return a == entry.id }
        return false
    }

    private func row(icon: String, title: String, subtitle: String, selected: Bool,
                     action: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 16).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium)).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .groupCard(selected: selected, padding: 8)
        .onTapGesture(perform: action)
    }
}

// MARK: - 상세

/// 보관한 작업의 상세 (읽기 전용)
struct ArchiveDetailView: View {
    let project: Project
    let entry: ArchivedWork
    @Binding var selection: ArchiveSelection?

    var body: some View {
        switch selection {
        case .document(_, let docID):
            if let doc = entry.documents.first(where: { $0.id == docID }) {
                ArchivedDocumentView(project: project, doc: doc, archivedAt: entry.archivedAt).id(doc.id)
            }
        case .plan:
            if let plan = entry.plan {
                ArchivedPlanView(project: project, plan: plan, archivedAt: entry.archivedAt).id(plan.id)
            }
        case .session:
            SessionDetailView(project: project, session: entry.session).id(entry.session.id)
        case .review(_, let round):
            ReviewDetailView(session: entry.session, round: round).id("\(entry.id)-\(round)")
        case .result, .none:
            ArchivedResultView(entry: entry, selection: $selection).id(entry.id)
        }
    }
}

/// 보관 화면 공통 머리글
private struct ArchiveHeader<Trailing: View>: View {
    let icon: String
    let title: String
    let subtitle: String
    let archivedAt: Date
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: icon).font(.title2).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.bold()).lineLimit(2).textSelection(.enabled)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                Label("\(archivedAt.koShort) 보관", systemImage: "archivebox").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            trailing.buttonStyle(.bordered)
        }
        .padding(16)
    }
}

/// 보관한 문서: 분석(대화) / 원문
private struct ArchivedDocumentView: View {
    @EnvironmentObject private var store: ProjectStore
    let project: Project
    let doc: DocumentItem
    let archivedAt: Date
    @State private var tab = 0

    var body: some View {
        let folder = store.folderURL(of: doc, in: project)
        VStack(spacing: 0) {
            ArchiveHeader(icon: DocumentKind(url: doc.url).icon, title: doc.title, subtitle: doc.sourceLabel,
                          archivedAt: archivedAt) {
                if let url = URL(string: doc.url), !doc.isWritten {
                    Link(destination: url) { Image(systemName: "safari") }.help("Dooray 에서 열기")
                }
                Button { store.revealInFinder(folder) } label: { Image(systemName: "folder") }
                    .help("문서 폴더를 Finder 에서 열기")
            }
            Picker("", selection: $tab) {
                Text("분석").tag(0)
                Text("원문").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 240)
            .padding(.bottom, 8)
            Divider()
            if tab == 0 {
                if doc.conversation.messages.isEmpty {
                    empty("분석 기록이 없습니다.")
                } else {
                    MessagesView(messages: doc.conversation.messages)
                }
            } else if let text = store.sourceText(of: doc, in: project) {
                MarkdownDocumentView(markdown: text)
            } else {
                empty("원문 파일이 없습니다.\n\(abbreviatePath(folder.path))")
            }
        }
    }
}

/// 보관한 계획: 계획 / 대화
private struct ArchivedPlanView: View {
    @EnvironmentObject private var store: ProjectStore
    let project: Project
    let plan: PlanSession
    let archivedAt: Date
    @State private var tab = 0

    var body: some View {
        let folder = store.planFolderURL(of: plan, in: project)
        VStack(spacing: 0) {
            ArchiveHeader(icon: "list.bullet.clipboard", title: plan.title,
                          subtitle: "문서 \(plan.documentIDs.count)개 · \(plan.createdAt.koShort) 작성", archivedAt: archivedAt) {
                Button { store.revealInFinder(folder) } label: { Image(systemName: "folder") }
                    .help("계획 폴더를 Finder 에서 열기")
            }
            Picker("", selection: $tab) {
                Text("계획").tag(0)
                Text("대화").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 240)
            .padding(.bottom, 8)
            Divider()
            if tab == 0 {
                if let text = plan.plan { MarkdownDocumentView(markdown: text) } else { empty("저장된 계획이 없습니다.") }
            } else {
                MessagesView(messages: plan.conversation.messages)
            }
        }
    }
}

/// 보관한 작업의 결과: 완료 요약 · 커밋 · 리뷰
private struct ArchivedResultView: View {
    let entry: ArchivedWork
    @Binding var selection: ArchiveSelection?

    private var session: WorkSession { entry.session }

    var body: some View {
        let outcome = session.outcome(reviewing: false)
        VStack(spacing: 0) {
            ArchiveHeader(icon: outcome.icon, title: session.title,
                          subtitle: "\(outcome.label) · \(abbreviatePath(session.workDirectory))", archivedAt: entry.archivedAt) {
                Button { NSWorkspace.shared.open(URL(fileURLWithPath: session.runFolder).appendingPathComponent(WorkLauncher.promptFile)) } label: {
                    Image(systemName: "doc.text")
                }
                .help("작업 지시 열기")
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    section("완료 요약", icon: "text.quote") {
                        if let summary = session.completionSummary, !summary.isEmpty {
                            Text(summary).textSelection(.enabled)
                        } else if let done = session.completedAt {
                            Text("\(done.koShort)에 완료 신호를 받았습니다 (요약 없음).").foregroundStyle(.secondary)
                        } else {
                            Text("완료 신호 기록이 없습니다.").foregroundStyle(.secondary)
                        }
                    }
                    section("커밋", icon: "number") {
                        if let sha = session.commitRef {
                            Text("커밋 \(sha.prefix(10))").font(.callout.monospaced()).textSelection(.enabled)
                            if let pushed = session.pushedAt {
                                Text("\(pushed.koShort)에 푸시").foregroundStyle(.secondary)
                            }
                        } else {
                            Text("이 앱에서 커밋하지 않았습니다.").foregroundStyle(.secondary)
                        }
                    }
                    section("리뷰", icon: "checklist") {
                        let reviews = session.reviews ?? []
                        if reviews.isEmpty { Text("리뷰 기록이 없습니다.").foregroundStyle(.secondary) }
                        ForEach(reviews, id: \.round) { r in
                            ReviewRow(review: r, progress: nil)
                                .onTapGesture { selection = .review(archive: entry.id, round: r.round) }
                                .help("클릭: 리뷰 전문 보기")
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func section<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon).font(.headline)
            content()
        }
    }
}

private func empty(_ text: String) -> some View {
    Text(text)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
}
