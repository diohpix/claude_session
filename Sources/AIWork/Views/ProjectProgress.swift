import SwiftUI

/// 프로젝트 하나의 진행상황: 문서 → 계획 → 작업 → 리뷰 → 결과 단계별 상태와, 지금 가장 눈여겨볼 한 줄.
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

/// 사이드바의 프로젝트 한 줄: 이름 · 단계 막대 · 지금 상태
struct ProjectProgressRow: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var monitor: ClaudeSessionMonitor
    let project: Project
    /// 이 프로젝트 작업 디렉터리에서 연 세션 수
    let sessionCount: Int

    var body: some View {
        let progress = ProjectProgress(project: project, store: store, monitor: monitor)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up").foregroundStyle(.secondary)
                Text(project.name).font(.body.weight(.medium)).lineLimit(1)
                Spacer(minLength: 4)
                if progress.isBusy { ProgressView().controlSize(.mini) }
                if sessionCount > 0 {
                    Text("\(sessionCount)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        .help("이 프로젝트 작업 디렉터리에서 연 세션 \(sessionCount)개")
                }
            }
            HStack(spacing: 3) {
                ForEach(progress.steps) { step in
                    Capsule()
                        .fill(ProjectProgress.color(step.state))
                        .frame(height: 4)
                        .help("\(step.id): \(Self.label(step.state))")
                }
            }
            .padding(.leading, 22)
            if let status = progress.status {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(progress.statusState == .pending ? Color.secondary : ProjectProgress.color(progress.statusState))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 22)
            }
        }
        .padding(.vertical, 3)
    }

    private static func label(_ state: ProjectProgress.StepState) -> String {
        switch state {
        case .pending: return "아직"
        case .active: return "진행 중"
        case .done: return "끝남"
        case .attention: return "확인 필요"
        case .waiting: return "결정 대기"
        }
    }
}
