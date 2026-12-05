import AppKit
import SwiftUI

// MARK: - 카드 안의 결과 단계

/// 작업 세션 카드의 마지막 단계 한 줄: 지금 상태와 다음에 할 일.
struct ResultStepRow: View {
    let session: WorkSession
    let outcome: WorkSession.Outcome
    let changeCount: Int
    var isSelected = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: outcome.icon)
                .foregroundStyle(ResultDetailView.color(outcome))
                .frame(width: 16)
            Text(ResultDetailView.nextStep(outcome, changeCount: changeCount, hasGit: session.baseRef != nil))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3).padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? Color.accentColor.opacity(0.25) : .clear))
        .contentShape(Rectangle())
        .help("클릭: 결과 보기 (완료 요약 · 변경 · 리뷰 · 커밋/푸시)")
    }
}

// MARK: - 오른쪽 상세

/// 작업 세션의 결과를 한 화면에: 완료 요약 → 변경된 파일 → 리뷰 → 커밋 / 푸시.
struct ResultDetailView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var monitor: ClaudeSessionMonitor
    let session: WorkSession
    /// 파일·리뷰를 누르면 그 상세로 간다
    @Binding var changeSelection: ChangeSelection?

    @State private var changes: [Git.FileChange] = []
    @State private var loadError: String?
    @State private var showCommit = false
    @State private var resultText: String?

    private var outcome: WorkSession.Outcome { session.outcome(reviewing: store.isReviewing(session.id)) }
    /// 실행 중이거나 리뷰 중이면 커밋하지 않는다
    private var busy: Bool { monitor.live[session.id] != nil || store.isReviewing(session.id) }
    private var dir: URL { URL(fileURLWithPath: session.workDirectory, isDirectory: true) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    summarySection
                    changesSection
                    reviewSection
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: [session.commitRef ?? "", "\(session.reviews?.count ?? 0)", session.completedAt?.description ?? ""]) {
            await reload()
        }
        .sheet(isPresented: $showCommit) {
            CommitSheet(session: session) { resultText = $0 }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(outcome.label, systemImage: outcome.icon)
                    .font(.callout.bold())
                    .foregroundStyle(Self.color(outcome))
                Text(session.title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer()
                Button("커밋…", systemImage: "checkmark.circle") { showCommit = true }
                    .disabled(busy || changes.isEmpty || session.baseRef == nil)
                    .help(busy ? "작업·리뷰가 끝난 뒤 커밋할 수 있습니다" : "모든 변경을 스테이징(git add -A)해 커밋")
                Button("푸시", systemImage: "arrow.up.circle") { push() }
                    .disabled(busy || session.commitRef == nil || session.pushedAt != nil)
                    .help(session.pushedAt != nil ? "이미 푸시했습니다" : "현재 브랜치를 git push")
            }
            .buttonStyle(.bordered)
            HStack(spacing: 12) {
                Label(abbreviatePath(session.workDirectory), systemImage: "folder")
                if let branch = Git.currentBranch(dir) {
                    Label(branch, systemImage: "arrow.triangle.branch")
                }
                if let sha = session.commitRef {
                    Label("커밋 \(sha.prefix(7))", systemImage: "number").foregroundStyle(.green)
                }
                if let pushed = session.pushedAt {
                    Label("푸시 \(pushed.koRelative)", systemImage: "arrow.up").foregroundStyle(.green)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            Text(Self.nextStep(outcome, changeCount: changes.count, hasGit: session.baseRef != nil))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let resultText {
                Text(resultText).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var summarySection: some View {
        section("완료 요약", icon: "text.quote") {
            if let summary = session.completionSummary, !summary.isEmpty {
                Text(summary).textSelection(.enabled)
            } else if let done = session.completedAt {
                Text("claude 가 \(done.koShort)에 완료 신호를 보냈습니다 (요약 없음).").foregroundStyle(.secondary)
            } else {
                Text("아직 완료 신호를 받지 않았습니다.").foregroundStyle(.secondary)
            }
        }
    }

    private var changesSection: some View {
        section("변경된 파일", icon: "doc.on.doc", count: changes.isEmpty ? nil : changes.count) {
            if session.baseRef == nil {
                Text("git 저장소가 아니어서 변경 파일을 볼 수 없습니다.").foregroundStyle(.secondary)
            } else if let loadError {
                Text(loadError).foregroundStyle(.red)
            } else if changes.isEmpty {
                Text(session.commitRef != nil ? "커밋해서 남은 변경이 없습니다." : "변경된 파일이 없습니다.").foregroundStyle(.secondary)
            } else {
                let added = changes.compactMap(\.added).reduce(0, +)
                let removed = changes.compactMap(\.removed).reduce(0, +)
                Text("+\(added) / -\(removed)줄").font(.caption.monospaced()).foregroundStyle(.secondary)
                ForEach(changes) { c in
                    FileChangeRow(change: c)
                        .onTapGesture { changeSelection = .file(session: session.id, path: c.path) }
                        .help("클릭: diff 보기")
                }
            }
        }
    }

    private var reviewSection: some View {
        let reviews = session.reviews ?? []
        return section("리뷰", icon: "checklist") {
            if reviews.isEmpty {
                Text(ProjectStore.reviewLoopEnabled ? "리뷰 기록이 없습니다." : "설정에서 리뷰 루프가 꺼져 있습니다.")
                    .foregroundStyle(.secondary)
            }
            ForEach(reviews, id: \.round) { r in
                ReviewRow(review: r, progress: r.verdict == .running ? store.reviewProgress[session.id] : nil)
                    .onTapGesture { changeSelection = .review(session: session.id, round: r.round) }
                    .help("클릭: 리뷰 전문 보기")
            }
            if let history = session.reviewHistory, !history.isEmpty {
                Text("이전 계획에서 받은 리뷰 \(history.count)회는 목록에서 뺐습니다.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    private func section<Content: View>(_ title: String, icon: String, count: Int? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(.secondary)
                Text(title).font(.headline)
                if let count {
                    Text("\(count)").font(.caption.bold()).foregroundStyle(.secondary)
                }
            }
            content()
                .padding(.leading, 22)
        }
    }

    private func reload() async {
        guard let base = session.baseRef else { changes = []; return }
        let dir = self.dir
        let result = await Task.detached { Result { try Git.changes(dir, base: base) } }.value
        switch result {
        case .success(let c): changes = c; loadError = nil
        case .failure(let e): loadError = e.localizedDescription
        }
    }

    private func push() {
        do {
            let out = try store.push(session.id)
            resultText = "푸시했습니다. " + out.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            resultText = error.localizedDescription
        }
    }

    static func color(_ outcome: WorkSession.Outcome) -> Color {
        switch outcome {
        case .working, .reviewing: return .secondary
        case .needsAttention: return .orange
        case .readyToCommit: return .blue
        case .committed, .pushed: return .green
        }
    }

    /// 상태마다 다음에 할 일 한 줄
    static func nextStep(_ outcome: WorkSession.Outcome, changeCount: Int, hasGit: Bool) -> String {
        switch outcome {
        case .working: return "작업이 끝나면(완료 신호) 결과가 여기에 정리됩니다."
        case .reviewing: return "리뷰가 끝나면 결과가 정리됩니다."
        case .needsAttention: return "리뷰 내용을 확인하고 직접 고치거나 커밋 여부를 정하세요."
        case .readyToCommit:
            if !hasGit { return "작업이 끝났습니다. git 저장소가 아니라 커밋할 수 없습니다." }
            return changeCount == 0 ? "작업이 끝났습니다. 변경된 파일이 없습니다." : "변경 \(changeCount)개를 확인하고 커밋하세요."
        case .committed: return "커밋했습니다. 필요하면 푸시하세요."
        case .pushed: return "푸시까지 끝났습니다."
        }
    }
}
