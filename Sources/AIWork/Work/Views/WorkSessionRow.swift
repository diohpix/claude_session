import SwiftUI

/// 문서 목록 하단의 "작업 세션" 행.
struct WorkSessionRow: View {
    let session: WorkSession
    let live: ClaudeSessionMonitor.Live?
    let activity: ClaudeSessionMonitor.Activity?
    var isSelected = false
    var hidden = false
    var open: () -> Void
    var select: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            statusDot.padding(.top, 5)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(session.title).font(.body.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 4)
                    if let review = session.lastReview {
                        Label(review.verdict == .running ? "리뷰 \(review.round)/\(ReviewRound.maxRounds)"
                              : review.verdict == .pass ? "리뷰 통과"
                              : review.verdict == .fix ? "지적 \(review.round)회" : "리뷰 실패",
                              systemImage: SessionReviewView.icon(review.verdict))
                            .font(.caption2.bold())
                            .foregroundStyle(SessionReviewView.color(review.verdict))
                    } else if session.completedAt != nil {
                        Label("완료", systemImage: "checkmark.seal.fill")
                            .font(.caption2.bold())
                            .foregroundStyle(.green)
                            .help(session.completionSummary ?? "claude 가 완료 신호를 보냈습니다")
                    }
                    if hidden {
                        Image(systemName: "eye.slash").font(.caption2).foregroundStyle(.secondary)
                            .help("터미널을 숨겼습니다 (작업 중)")
                    }
                    Text(live?.label ?? (starting ? "시작 중" : "종료됨"))
                        .font(.caption2.bold())
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(statusColor.opacity(0.22)))
                        .foregroundStyle(live == nil && !starting ? Color.secondary : statusColor)
                }
                if let summary = session.completionSummary {
                    Text(summary).font(.caption).foregroundStyle(.green).lineLimit(2)
                } else if let text = activity?.lastText {
                    Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                    Text(URL(fileURLWithPath: session.workDirectory).lastPathComponent)
                    if let branch = WorkLauncher.gitBranch(of: URL(fileURLWithPath: session.workDirectory)) {
                        Text("⎇ \(branch)")
                    }
                    Spacer()
                    Text((activity?.lastActivity ?? session.startedAt).koRelative)
                    Button(live == nil && !starting ? "이어서 열기" : "이동", action: open)
                        .buttonStyle(.borderless)
                        .disabled(starting)
                        .font(.caption2.bold())
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.25) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .help(live == nil ? "클릭: 대화 내용 보기" : "클릭: 대화 내용 보기 + 터미널을 앞으로")
    }

    /// 방금 터미널에 띄워 claude 가 아직 뜨지 않은 세션 (이때 '종료됨' 으로 보이지 않게)
    private var starting: Bool {
        live == nil && session.completedAt == nil && session.startedAt > Date().addingTimeInterval(-60)
    }

    private var statusColor: Color {
        if starting { return .orange }
        switch live?.status {
        case "busy": return .orange
        case "waiting": return .red
        case "idle": return .green
        case "shell": return .blue
        case nil: return .gray
        default: return .green
        }
    }

    @ViewBuilder
    private var statusDot: some View {
        if live?.status == "busy" || starting {
            ProgressView().controlSize(.mini).frame(width: 8, height: 8)
        } else {
            Circle().fill(statusColor).frame(width: 8, height: 8)
        }
    }
}

/// 작업 세션 하나를 카드로 묶는다: 작업(세션) → 변경된 파일 → 리뷰
struct WorkSessionCard: View {
    let session: WorkSession
    let live: ClaudeSessionMonitor.Live?
    let activity: ClaudeSessionMonitor.Activity?
    var hidden = false
    var isSelected = false
    @Binding var expanded: Bool
    @Binding var changeSelection: ChangeSelection?
    var open: () -> Void
    var select: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 2) {
                Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 14, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(expanded ? "접기" : "변경된 파일 · 리뷰 펼치기")
                .padding(.top, 2)
                WorkSessionRow(session: session, live: live, activity: activity,
                               isSelected: false, hidden: hidden, open: open, select: select)
            }
            if expanded {
                Divider().padding(.vertical, 8)
                SessionPipelineSteps(session: session, selection: $changeSelection)
                    .padding(.leading, 6)
            }
        }
        .groupCard(selected: isSelected)
    }
}

/// 목록의 한 구역 (작업 디렉터리 / 문서 / 계획 세션 / 작업 세션). 머리글 막대 + 항목 카드들.
struct GroupPanel<Actions: View, Content: View>: View {
    let title: String
    let icon: String
    var count: Int?
    /// AI 가 만든 구역이면 색을 입힌다
    var tint: Color? = nil
    @ViewBuilder var actions: Actions
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(tint ?? .secondary).frame(width: 18)
                Text(title).font(.headline)
                if let count, count > 0 {
                    Text("\(count)").font(.caption.bold()).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.18)))
                }
                Spacer(minLength: 4)
                HStack(spacing: 10) { actions }
                    .buttonStyle(.borderless)
                    .font(.callout)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(tint.map { $0.opacity(0.07) } ?? Color.primary.opacity(0.05))
            Divider()
            VStack(alignment: .leading, spacing: 6) { content }
                .padding(8)
        }
        .background(RoundedRectangle(cornerRadius: 12)
            .fill(tint.map { $0.opacity(0.02) } ?? Color(nsColor: .windowBackgroundColor)))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(tint.map { $0.opacity(0.3) } ?? Color.secondary.opacity(0.3)))
    }
}

/// 목록을 두 영역으로 나누는 머리글: 사용자가 준비하는 것 / AI 가 만들어 내는 것
struct ZoneHeader: View {
    let title: String
    let subtitle: String
    let icon: String
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.title3).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.title3.weight(.bold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 4)
        .padding(.top, 10)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 0, trailing: 12))
    }
}

extension Color {
    /// AI 가 만든 것(계획·작업 세션)을 나타내는 색 — 시스템 강조색을 옅게
    static let aiTint = Color.accentColor
}

/// 카드에 마우스를 올리면 오른쪽 위에 나타나는 작은 버튼
struct HoverAction {
    var icon: String
    var help: String
    var color: Color = .secondary
    var disabled = false
    var action: () -> Void
}

struct HoverActionButtons: ViewModifier {
    let actions: [HoverAction]
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topTrailing) {
                if hovering {
                    HStack(spacing: 4) {
                        ForEach(actions.indices, id: \.self) { i in
                            let a = actions[i]
                            Button(action: a.action) {
                                Image(systemName: a.icon)
                                    .font(.caption)
                                    .padding(5)
                                    .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                                    .overlay(Circle().stroke(Color.secondary.opacity(0.3)))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(a.color)
                            .disabled(a.disabled)
                            .opacity(a.disabled ? 0.4 : 1)
                            .help(a.help)
                        }
                    }
                    .padding(6)
                    .transition(.opacity)
                }
            }
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
    }
}

extension View {
    func hoverActions(_ actions: [HoverAction]) -> some View {
        modifier(HoverActionButtons(actions: actions))
    }

    func hoverDelete(_ help: String, action: @escaping () -> Void) -> some View {
        hoverActions([HoverAction(icon: "trash", help: help, color: .red, action: action)])
    }
}

/// 패널이 비어 있을 때 보여 주는 추가 버튼
struct PanelEmptyButton: View {
    let title: String
    let icon: String
    let action: () -> Void
    init(_ title: String, icon: String, action: @escaping () -> Void) {
        self.title = title; self.icon = icon; self.action = action
    }
    var body: some View {
        Button(action: action) { Label(title, systemImage: icon) }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .padding(6)
    }
}

extension View {
    /// 패널 하나를 목록의 한 줄로 (구분선·기본 배경 없이, 패널 사이 간격)
    func panelRow() -> some View {
        self
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 10, bottom: 10, trailing: 10))
    }

    /// 목록 항목을 둥근 카드로 묶는다 (작업 디렉터리 · 문서 · 계획 세션 · 작업 세션 공용)
    func groupCard(selected: Bool, padding: CGFloat = 10) -> some View {
        self
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(selected ? Color.accentColor.opacity(0.7) : Color.secondary.opacity(0.15),
                            lineWidth: selected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}
