import SwiftUI

/// 프로젝트 하나의 진행상황: 문서 → 계획 → 작업 → 리뷰 → 결과 단계별 상태로, 지금 가장 눈여겨볼 한 줄을 고른다.
struct ProjectProgress {
    enum StepState {
        /// 아직 안 함
        case pending
        /// 진행 중
        case active
        case done
        /// 사용자가 봐야 함 (입력 대기, 실패, 지적 남음)
        case attention
        /// 끝났고 사용자의 결정을 기다림 (커밋 대기)
        case waiting
    }

    struct Step: Identifiable {
        let id: String
        let state: StepState
    }

    let steps: [Step]
    /// 예) "작업 중 · 결제 실패 재시도", "커밋 대기"
    let status: String?
    let statusState: StepState
    /// 무언가 돌고 있음 (스피너)
    let isBusy: Bool
    /// 작업 중일 때 AI 의 마지막 응답 한 줄 (말풍선 둘째 줄)
    let lastLine: String?

    @MainActor
    init(project: Project, store: ProjectStore, monitor: ClaudeSessionMonitor) {
        // 문서
        let docs = project.documents
        let docsActive = docs.filter { $0.status == .fetching || $0.status == .analyzing }
        let docState: StepState = docs.isEmpty ? .pending
            : !docsActive.isEmpty ? .active
            : docs.allSatisfy({ $0.status == .failed }) ? .attention : .done

        // 계획 (프로젝트당 하나, 최근 것이 앞)
        let plan = project.planSessions?.first
        let planState: StepState = switch plan?.status {
        case nil: .pending
        case .running: .active
        case .done: .done
        case .failed: .attention
        }

        // 작업 · 리뷰 · 결과: 가장 최근 작업 세션 기준
        let session = (project.workSessions ?? []).max { $0.startedAt < $1.startedAt }
        let live = session.flatMap { monitor.live[$0.id] }
        let reviewing = session.map { store.isReviewing($0.id) } ?? false
        let outcome = session?.outcome(reviewing: reviewing)

        let workState: StepState
        if let session {
            if live?.status == "waiting" { workState = .attention }
            else if live != nil, session.completedAt == nil { workState = .active }
            else if session.completedAt != nil || session.lastReview != nil { workState = .done }
            else { workState = .attention }  // 완료 신호 없이 끝남
        } else {
            workState = .pending
        }

        let reviewState: StepState = switch session?.lastReview?.verdict {
        case nil: reviewing ? .active : .pending
        case .running: .active
        case .pass: .done
        case .fix: outcome == .needsAttention ? .attention : .active
        case .failed: .attention
        }

        let resultState: StepState = switch outcome {
        case nil, .working, .reviewing: .pending
        case .needsAttention: .attention
        case .readyToCommit: .waiting
        case .committed, .pushed: .done
        }

        steps = [
            Step(id: "문서", state: docState),
            Step(id: "계획", state: planState),
            Step(id: "작업", state: workState),
            Step(id: "리뷰", state: reviewState),
            Step(id: "결과", state: resultState),
        ]

        // 한 줄 상태: 사용자가 봐야 할 것 → 돌고 있는 것 → 결정할 것 순
        let title = session.map { " · \($0.title)" } ?? ""
        if live?.status == "waiting" {
            status = "입력 대기" + title; statusState = .attention
        } else if workState == .active {
            status = (monitor.hidden.contains(session?.id ?? "") ? "작업 중 (숨김)" : "작업 중") + title; statusState = .active
        } else if reviewState == .active {
            let round = session?.lastReview?.round ?? 1
            status = "리뷰 \(round)/\(ReviewRound.maxRounds)" + title; statusState = .active
        } else if planState == .active {
            status = "계획 작성 중"; statusState = .active
        } else if !docsActive.isEmpty {
            status = "문서 \(docsActive.count)개 " + (docsActive.contains { $0.status == .fetching } ? "가져오는 중" : "분석 중")
            statusState = .active
        } else if store.autoBatches[project.id] != nil {
            status = "자동 진행 중"; statusState = .active
        } else if let outcome, outcome == .needsAttention {
            status = "확인 필요" + title; statusState = .attention
        } else if planState == .attention {
            status = "계획 실패"; statusState = .attention
        } else if let outcome, outcome == .readyToCommit {
            status = "커밋 대기" + title; statusState = .waiting
        } else if let outcome, outcome == .committed || outcome == .pushed {
            status = outcome.label + title; statusState = .done
        } else if plan?.status == .done {
            status = "계획 준비됨"; statusState = .waiting
        } else if !docs.isEmpty {
            status = "문서 \(docs.count)개"; statusState = .pending
        } else {
            status = nil; statusState = .pending
        }
        isBusy = statusState == .active
        if let session, live != nil || reviewing,
           let text = monitor.activity[session.id]?.lastText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            lastLine = text.split(separator: "\n").last.map(String.init)
        } else {
            lastLine = nil
        }
    }

    static func color(_ state: StepState) -> Color {
        switch state {
        case .pending: return .secondary.opacity(0.35)
        case .active: return .orange
        case .done: return .green
        case .attention: return .red
        case .waiting: return .blue
        }
    }
}

/// 사이드바의 프로젝트 한 줄: 이름, 그 아래 지금 상태를 말풍선으로
struct ProjectProgressRow: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var monitor: ClaudeSessionMonitor
    let project: Project
    /// 이 프로젝트 작업 디렉터리에서 연 세션 수
    let sessionCount: Int

    var body: some View {
        let progress = ProjectProgress(project: project, store: store, monitor: monitor)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up").foregroundStyle(.secondary)
                Text(project.name).font(.body.weight(.medium)).lineLimit(1)
                Spacer(minLength: 4)
                if sessionCount > 0 {
                    Text("\(sessionCount)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        .help("이 프로젝트 작업 디렉터리에서 연 세션 \(sessionCount)개")
                }
            }
            if let status = progress.status {
                StatusBubble(status: status, detail: progress.lastLine,
                             state: progress.statusState, busy: progress.isBusy)
                    .padding(.leading, 16)
            }
        }
        .padding(.vertical, 3)
    }
}

/// 왼쪽 위에 꼬리가 달린 작은 말풍선
struct StatusBubble: View {
    let status: String
    var detail: String?
    let state: ProjectProgress.StepState
    var busy = false

    private var tint: Color {
        state == .pending ? .secondary : ProjectProgress.color(state)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                if busy {
                    ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10)
                } else {
                    Circle().fill(tint).frame(width: 6, height: 6)
                }
                Text(status)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(state == .pending ? Color.secondary : Color.primary)
                    .lineLimit(1)
            }
            if let detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 5)
        .padding(.bottom, 5)
        .background(BubbleShape().fill(tint.opacity(state == .pending ? 0.12 : 0.16)))
        .padding(.top, 4)  // 꼬리 자리
        .help(detail.map { "\(status)\n\($0)" } ?? status)
    }
}

/// 둥근 사각형 + 왼쪽 위로 솟은 꼬리 (꼬리 높이 4pt 는 사각형 위로 나간다)
struct BubbleShape: Shape {
    var radius: CGFloat = 8
    var tailX: CGFloat = 10
    var tailWidth: CGFloat = 8
    var tailHeight: CGFloat = 4

    func path(in rect: CGRect) -> Path {
        var p = Path(roundedRect: rect, cornerRadius: radius)
        p.move(to: CGPoint(x: rect.minX + tailX, y: rect.minY + 0.5))
        p.addLine(to: CGPoint(x: rect.minX + tailX + tailWidth / 2 - 2, y: rect.minY - tailHeight))
        p.addLine(to: CGPoint(x: rect.minX + tailX + tailWidth, y: rect.minY + 0.5))
        p.closeSubpath()
        return p
    }
}
