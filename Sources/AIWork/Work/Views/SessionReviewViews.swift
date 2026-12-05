import AppKit
import SwiftUI

/// 문서 목록에서 변경 파일·리뷰 항목을 골랐을 때 오른쪽 상세에 보여 줄 것
enum ChangeSelection: Hashable {
    case file(session: String, path: String)
    case review(session: String, round: Int)
    /// 결과 단계 (완료 요약 · 변경 · 리뷰 · 커밋/푸시)
    case result(session: String)

    var sessionID: String {
        switch self {
        case .file(let s, _), .review(let s, _), .result(let s): return s
        }
    }
}

// MARK: - 작업 세션 카드 안의 단계 (변경된 파일 → 리뷰)

/// 작업 세션 카드 안에서 "작업" 다음에 이어지는 단계: 변경된 파일 → 리뷰
struct SessionPipelineSteps: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var monitor: ClaudeSessionMonitor
    let session: WorkSession
    @Binding var selection: ChangeSelection?

    @State private var changes: [Git.FileChange] = []
    @State private var loadError: String?
    @State private var showCommit = false
    @State private var resultText: String?
    /// 변경된 파일 목록 펼침 (모든 카드 공통, 기억함)
    @AppStorage("pipeline.filesExpanded") private var filesExpanded = true

    private var dir: URL { URL(fileURLWithPath: session.workDirectory, isDirectory: true) }
    /// 실행 중이거나 리뷰 중이면 커밋하지 않는다
    private var busy: Bool { monitor.live[session.id] != nil || store.isReviewing(session.id) }

    /// 다시 읽을 시점: 세션 바뀜, 리뷰·완료·커밋, 실행 상태 변화, 마지막 활동
    private var reloadKey: String {
        [session.id, "\(session.reviews?.count ?? 0)", session.lastReview?.verdict.rawValue ?? "",
         session.commitRef ?? "", session.completedAt?.description ?? "",
         monitor.live[session.id]?.status ?? "-",
         monitor.activity[session.id]?.lastActivity?.description ?? ""].joined(separator: "|")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PipelineStep(icon: "doc.on.doc", title: "변경된 파일",
                         count: changes.isEmpty ? nil : changes.count, isLast: false,
                         expanded: $filesExpanded) {
                HStack(spacing: 10) {
                    if let sha = session.commitRef {
                        Text("커밋됨 \(sha.prefix(7))").font(.caption2.monospaced()).foregroundStyle(.green)
                    }
                    Button("커밋…") { showCommit = true }
                        .disabled(busy || changes.isEmpty || session.baseRef == nil)
                        .help(busy ? "작업·리뷰가 끝난 뒤 커밋할 수 있습니다" : "모든 변경을 스테이징(git add -A)해 커밋")
                    Button("푸시") { push() }
                        .disabled(busy || session.commitRef == nil)
                        .help("현재 브랜치를 git push")
                }
                .buttonStyle(.borderless)
                .font(.caption)
            } content: {
                if session.baseRef == nil {
                    StepNote("git 저장소가 아니어서 변경 파일을 볼 수 없습니다.")
                } else if let loadError {
                    StepNote(loadError, color: .red)
                } else if changes.isEmpty {
                    StepNote("변경된 파일이 없습니다.")
                }
                ForEach(changes) { c in
                    FileChangeRow(change: c, isSelected: selection == .file(session: session.id, path: c.path))
                        .onTapGesture { selection = .file(session: session.id, path: c.path) }
                }
                if let resultText {
                    StepNote(resultText)
                }
            }

            let reviews = session.reviews ?? []
            PipelineStep(icon: "checklist", title: "리뷰", count: nil, isLast: false) {
                if let last = session.lastReview {
                    Text(SessionChangesSections.summary(last)).font(.caption.bold())
                        .foregroundStyle(SessionReviewView.color(last.verdict))
                }
            } content: {
                if reviews.isEmpty {
                    StepNote(ProjectStore.reviewLoopEnabled
                             ? "완료 신호를 받으면 변경 사항을 리뷰합니다 (최대 \(ReviewRound.maxRounds)회)."
                             : "설정에서 리뷰 루프가 꺼져 있습니다.")
                }
                ForEach(reviews, id: \.round) { r in
                    ReviewRow(review: r, progress: r.verdict == .running ? store.reviewProgress[session.id] : nil,
                              isSelected: selection == .review(session: session.id, round: r.round))
                        .onTapGesture { selection = .review(session: session.id, round: r.round) }
                        .contextMenu {
                            if let file = r.file {
                                Button("리뷰 파일 열기") { NSWorkspace.shared.open(URL(fileURLWithPath: file)) }
                            }
                            if r.verdict == .running {
                                Button("리뷰 취소") { store.cancelReview(session.id) }
                            }
                        }
                }
            }

            let outcome = session.outcome(reviewing: store.isReviewing(session.id),
                                          awaitingReply: monitor.awaitingReply.contains(session.id))
            PipelineStep(icon: "flag.checkered", title: "결과", count: nil, isLast: true) {
                Label(outcome.label, systemImage: outcome.icon)
                    .font(.caption.bold())
                    .foregroundStyle(ResultDetailView.color(outcome))
            } content: {
                ResultStepRow(session: session, outcome: outcome, changeCount: changes.count,
                              isSelected: selection == .result(session: session.id))
                    .onTapGesture { selection = .result(session: session.id) }
            }
        }
        .task(id: reloadKey) { await reload() }
        .sheet(isPresented: $showCommit) {
            CommitSheet(session: session) { resultText = $0 }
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
}

/// 카드 안의 한 단계: 왼쪽 아이콘 + 아래로 이어지는 세로선, 오른쪽에 제목·내용
struct PipelineStep<Trailing: View, Content: View>: View {
    let icon: String
    let title: String
    var count: Int?
    var isLast: Bool
    /// 주면 제목 옆 ▸ 로 내용을 접고 펼 수 있다 (true = 펼침)
    var expanded: Binding<Bool>? = nil
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    private var isExpanded: Bool { expanded?.wrappedValue ?? true }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(spacing: 0) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.secondary.opacity(0.15)))
                if !isLast {
                    Rectangle().fill(Color.secondary.opacity(0.3)).frame(width: 1.5)
                        .frame(maxHeight: .infinity)
                }
            }
            .frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if let expanded {
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) { expanded.wrappedValue.toggle() }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                Text(title).font(.callout.weight(.semibold))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(isExpanded ? "접기" : "펼치기")
                    } else {
                        Text(title).font(.callout.weight(.semibold))
                    }
                    if let count {
                        Text("\(count)").font(.caption2.bold())
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.2)))
                    }
                    Spacer()
                    trailing
                }
                .frame(minHeight: 20)
                if isExpanded { content }
            }
            .padding(.bottom, isLast ? 0 : 10)
        }
        // 높이는 내용 기준. 세로선(maxHeight: .infinity)이 목록 행이 제안한 예전 높이를 받아
        // 접은 뒤에도 빈 공간이 남지 않게 한다.
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct StepNote: View {
    let text: String
    var color: Color = .secondary
    init(_ text: String, color: Color = .secondary) { self.text = text; self.color = color }
    var body: some View {
        Text(text).font(.caption).foregroundStyle(color).lineLimit(3).textSelection(.enabled)
    }
}

enum SessionChangesSections {
    static func summary(_ r: ReviewRound) -> String {
        switch r.verdict {
        case .running: return "\(r.round)/\(ReviewRound.maxRounds) 진행 중"
        case .pass: return "통과"
        case .fix: return r.round >= ReviewRound.maxRounds ? "\(r.round)회 후에도 지적 남음" : "지적 반영 중"
        case .failed: return "실패"
        }
    }
}

struct FileChangeRow: View {
    let change: Git.FileChange
    var isSelected = false

    var body: some View {
        HStack(spacing: 6) {
            Text(change.isNew ? "A" : "M").font(.caption.monospaced().bold())
                .foregroundStyle(change.isNew ? .green : .orange)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 0) {
                Text((change.path as NSString).lastPathComponent).lineLimit(1)
                let folder = (change.path as NSString).deletingLastPathComponent
                if !folder.isEmpty {
                    Text(folder).font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 4)
            if let a = change.added { Text("+\(a)").foregroundStyle(.green).font(.caption.monospaced()) }
            if let r = change.removed, r > 0 { Text("-\(r)").foregroundStyle(.red).font(.caption.monospaced()) }
        }
        .padding(.vertical, 1).padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? Color.accentColor.opacity(0.25) : .clear))
        .contentShape(Rectangle())
    }
}

struct ReviewRow: View {
    let review: ReviewRound
    var progress: String?
    var isSelected = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Group {
                if review.verdict == .running {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: SessionReviewView.icon(review.verdict))
                        .foregroundStyle(SessionReviewView.color(review.verdict))
                }
            }
            .frame(width: 16).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("\(review.round)회차").font(.body.weight(.medium))
                    Text(label).font(.caption2.bold()).foregroundStyle(SessionReviewView.color(review.verdict))
                    Spacer()
                    Text(review.startedAt.koRelative).font(.caption2).foregroundStyle(.tertiary)
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 2).padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? Color.accentColor.opacity(0.25) : .clear))
        .contentShape(Rectangle())
    }

    private var label: String {
        switch review.verdict {
        case .running: return "리뷰 중"
        case .pass: return "통과"
        case .fix: return "지적 있음"
        case .failed: return "실패"
        }
    }

    private var subtitle: String {
        if let progress { return progress }
        if let error = review.error { return error }
        // 첫 지적 제목 (예: "1. [높음] …")
        let lines = review.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let count = lines.filter { $0.range(of: #"^\d+\.\s*\["#, options: .regularExpression) != nil }.count
        let first = lines.first { $0.range(of: #"^\d+\.\s*\["#, options: .regularExpression) != nil }
        if let first { return count > 1 ? "\(first) 외 \(count - 1)건" : first }
        return review.verdict == .pass ? "지적 없음" : ""
    }
}

// MARK: - 상세 (오른쪽)

/// 변경 파일 하나의 diff
struct FileDiffView: View {
    let session: WorkSession
    let path: String
    @State private var diff = ""

    private var dir: URL { URL(fileURLWithPath: session.workDirectory, isDirectory: true) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                Image(systemName: "doc.text.magnifyingglass").font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text((path as NSString).lastPathComponent).font(.title2.bold()).textSelection(.enabled)
                    Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Text("\(session.title) · 시작 시점 \(session.baseRef?.prefix(8) ?? "") 대비")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { NSWorkspace.shared.open(dir.appendingPathComponent(path)) } label: { Image(systemName: "arrow.up.forward.app") }
                    .buttonStyle(.bordered).help("파일 열기")
                Button { NSWorkspace.shared.activateFileViewerSelecting([dir.appendingPathComponent(path)]) } label: { Image(systemName: "folder") }
                    .buttonStyle(.bordered).help("Finder 에서 보기")
            }
            .padding(16)
            Divider()
            ScrollView([.vertical, .horizontal]) {
                Text(attributed)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .task(id: "\(session.id)|\(path)|\(session.reviews?.count ?? 0)") { await load() }
    }

    private var attributed: AttributedString {
        if diff.isEmpty { return AttributedString("변경 내용이 없습니다.") }
        var out = AttributedString()
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            var a = AttributedString(line + "\n")
            if line.hasPrefix("+"), !line.hasPrefix("+++") { a.foregroundColor = .green }
            else if line.hasPrefix("-"), !line.hasPrefix("---") { a.foregroundColor = .red }
            else if line.hasPrefix("@@") { a.foregroundColor = .blue }
            else if line.hasPrefix("diff ") || line.hasPrefix("index ") || line.hasPrefix("+++") || line.hasPrefix("---") {
                a.foregroundColor = .secondary
            }
            out += a
        }
        return out
    }

    private func load() async {
        guard let base = session.baseRef else { return }
        let dir = self.dir, path = self.path
        diff = await Task.detached {
            if (try? Git.untracked(dir).contains(path)) == true {
                let body = (try? String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8)) ?? "(읽을 수 없는 파일)"
                return "+++ \(path) (새 파일)\n" + Git.lines(body).map { "+" + $0 }.joined(separator: "\n")
            }
            return (try? Git.run(["diff", base, "--", path], in: dir)) ?? ""
        }.value
    }
}

/// 리뷰 한 회차의 내용
struct ReviewDetailView: View {
    @EnvironmentObject private var store: ProjectStore
    let session: WorkSession
    let round: Int

    var body: some View {
        if let r = session.reviews?.first(where: { $0.round == round }) {
            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    Image(systemName: SessionReviewView.icon(r.verdict)).font(.title2)
                        .foregroundStyle(SessionReviewView.color(r.verdict))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("코드 리뷰 \(r.round)/\(ReviewRound.maxRounds)").font(.title2.bold())
                        Text("\(session.title) · \(r.startedAt.koShort)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let file = r.file {
                        Button { NSWorkspace.shared.open(URL(fileURLWithPath: file)) } label: { Image(systemName: "doc.text") }
                            .buttonStyle(.bordered).help("리뷰 파일 열기")
                    }
                    if r.verdict == .running {
                        Button("취소") { store.cancelReview(session.id) }.buttonStyle(.bordered)
                    }
                }
                .padding(16)
                Divider()
                if r.verdict == .running {
                    ProgressView(store.reviewProgress[session.id] ?? "리뷰 중…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    MarkdownDocumentView(markdown: r.error.map { "> ⚠️ \($0)" } ?? r.text)
                        .id("\(session.id)-\(r.round)-\(r.verdict.rawValue)")
                }
            }
        } else {
            ContentUnavailableView("리뷰를 찾을 수 없습니다", systemImage: "checklist")
        }
    }
}

/// 커밋 메시지 확인 → 커밋 (사용자가 결정)
struct CommitSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    let session: WorkSession
    var onDone: (String) -> Void
    @State private var message = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("커밋").font(.headline)
            HStack(spacing: 8) {
                if let review = session.lastReview {
                    Label("리뷰 " + SessionChangesSections.summary(review), systemImage: SessionReviewView.icon(review.verdict))
                        .foregroundStyle(SessionReviewView.color(review.verdict))
                } else {
                    Label("리뷰 전", systemImage: "circle.dashed").foregroundStyle(.secondary)
                }
                Spacer()
                if let branch = Git.currentBranch(URL(fileURLWithPath: session.workDirectory)) {
                    Label(branch, systemImage: "arrow.triangle.branch").foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            Text("작업 디렉터리의 모든 변경을 스테이징(git add -A)해 커밋합니다.").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $message)
                .font(.callout.monospaced())
                .frame(height: 120)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("커밋") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { message = session.title + (session.completionSummary.map { "\n\n" + $0 } ?? "") }
    }

    private func commit() {
        do {
            let sha = try store.commit(session.id, message: message.trimmingCharacters(in: .whitespacesAndNewlines))
            onDone("커밋했습니다: \(sha.prefix(8))")
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// 리뷰 상태 아이콘·색 (행·배지 공용)
enum SessionReviewView {
    static func icon(_ v: ReviewRound.Verdict) -> String {
        switch v {
        case .pass: return "checkmark.seal.fill"
        case .fix: return "exclamationmark.triangle.fill"
        case .running: return "hourglass"
        case .failed: return "xmark.octagon"
        }
    }

    static func color(_ v: ReviewRound.Verdict) -> Color {
        switch v {
        case .pass: return .green
        case .fix: return .orange
        case .running: return .secondary
        case .failed: return .red
        }
    }
}
