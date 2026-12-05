import SwiftUI

/// 창 맨 아래 상태 막대: Dooray 토큰 · Claude / Codex 사용량 · 완료 신호 서버.
struct StatusBar: View {
    @EnvironmentObject private var usage: UsageMonitors
    @EnvironmentObject private var completion: CompletionServer

    var body: some View {
        HStack(spacing: 14) {
            // 클릭하면 설정 창 (토큰 입력)
            SettingsLink {
                DoorayStatusItem()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            divider
            UsageStatusItem(monitor: usage.claude, title: "Claude 사용량", icon: "sparkle", tint: .orange,
                            cli: "Claude Code", loginHint: "터미널에서 claude 를 실행해 /login 으로 로그인하세요.")
            divider
            UsageStatusItem(monitor: usage.codex, title: "Codex 사용량", icon: "chevron.left.forwardslash.chevron.right", tint: .teal,
                            cli: "codex", loginHint: "터미널에서 codex login 으로 ChatGPT 계정에 로그인하세요.")
            Spacer(minLength: 8)
            completionItem
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(.bar)
    }

    private var divider: some View {
        Divider().frame(height: 12)
    }

    /// 작업 세션의 완료 신호를 받는 포트
    private var completionItem: some View {
        HStack(spacing: 4) {
            Image(systemName: "circle.fill")
                .font(.system(size: 6))
                .foregroundStyle(completion.listeningPort != nil ? .green : completion.error != nil ? .red : .gray)
            Text(completion.listeningPort.map { "완료 신호 :\($0)" } ?? "완료 신호 꺼짐")
                .foregroundStyle(.secondary)
        }
        .help(completion.error
              ?? (completion.listeningPort.map { "127.0.0.1:\($0) 에서 작업 세션의 완료 신호를 기다립니다." } ?? "완료 신호 서버를 시작하는 중입니다."))
    }
}

/// Dooray 토큰 상태 (있음 / 없음)
struct DoorayStatusItem: View {
    @State private var hasToken = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "d.square.fill").foregroundStyle(.blue)
            Text("Dooray")
            Image(systemName: "circle.fill")
                .font(.system(size: 6))
                .foregroundStyle(hasToken ? .green : .orange)
            Text(hasToken ? "토큰 있음" : "토큰 없음").foregroundStyle(.secondary)
        }
        .help(hasToken ? "Dooray API 를 직접 호출합니다. 클릭: 설정 열기" : "클릭해서 설정에서 Dooray API 토큰을 입력하세요.")
        .onAppear { hasToken = Placeholder.lookup(DoorayClient.tokenName) != nil }
        .onReceive(NotificationCenter.default.publisher(for: .secretsChanged)) { _ in
            hasToken = Placeholder.lookup(DoorayClient.tokenName) != nil
        }
    }
}

/// 사용량 한 묶음: 모델 이름과 한도별 사용률. 클릭하면 자세한 값(리셋 시각, 모델별 한도)과 새로 고침이 나온다.
struct UsageStatusItem: View {
    @ObservedObject var monitor: UsageMonitor
    let title: String
    let icon: String
    let tint: Color
    let cli: String
    let loginHint: String

    @State private var showDetail = false

    var body: some View {
        Button { showDetail.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).foregroundStyle(tint)
                Text(monitor.model ?? "기본 모델")
                    .truncationMode(.tail)
                compact
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .popover(isPresented: $showDetail, arrowEdge: .top) { detail }
    }

    /// 한도별 사용률 % 만 (5시간 10% 주간 7%). 모델별 한도는 자세히 보기에서. 로그인이 안 됐으면 상태만.
    @ViewBuilder
    private var compact: some View {
        if monitor.limits.isEmpty {
            if monitor.loading { ProgressView().controlSize(.mini) } else { loginBadge }
        } else {
            let shown = monitor.limits.filter { $0.model == nil }
            HStack(spacing: 8) {
                ForEach(shown.isEmpty ? monitor.limits : shown) { limit in
                    HStack(spacing: 3) {
                        Text(limit.label).foregroundStyle(.secondary)
                        Text("\(Int(limit.percent.rounded()))%")
                            .monospacedDigit().fontWeight(.semibold)
                            .foregroundStyle(UsageMeter.color(limit.percent))
                    }
                }
            }
            .fixedSize()
            .opacity(monitor.error == nil ? 1 : 0.5)
        }
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(tint)
                Text(title).font(.headline)
                Spacer()
                loginBadge
            }
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                Text(monitor.model ?? "기본 모델").lineLimit(1).truncationMode(.middle)
            }
            .font(.caption).foregroundStyle(.secondary)
            if let error = monitor.error, monitor.limits.isEmpty {
                Text(error).font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(monitor.limits) { limit in
                    UsageBar(limit: limit)
                }
                if let error = monitor.error {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            }
            HStack {
                if let at = monitor.updatedAt {
                    Text("확인: \(at.koRelative) · 5분마다 자동").font(.caption2).foregroundStyle(.tertiary)
                }
                Spacer()
                if monitor.loading { ProgressView().controlSize(.mini) }
                Button("새로 고침", systemImage: "arrow.clockwise", action: monitor.refresh)
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .disabled(monitor.loading)
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    /// ● 요금제 / 토큰 만료 / 로그아웃
    @ViewBuilder
    private var loginBadge: some View {
        let (color, text): (Color, String) = switch monitor.login {
        case .unknown: (.gray, "확인 중")
        case .loggedOut: (.red, "로그아웃")
        case .expired: (.orange, "토큰 만료")
        case .loggedIn(let plan): (.green, plan.map { $0.capitalized } ?? "로그인")
        }
        HStack(spacing: 4) {
            Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(color)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var helpText: String {
        var lines: [String] = []
        switch monitor.login {
        case .loggedOut: lines.append("\(cli) 에 로그인돼 있지 않습니다. \(loginHint)")
        case .expired: lines.append("로그인 토큰이 만료됐습니다. \(cli) 를 한 번 실행하면 갱신됩니다.")
        case .loggedIn(let plan): lines.append("\(cli) 로그인됨" + (plan.map { " · 요금제 \($0)" } ?? ""))
        case .unknown: break
        }
        lines.append("모델: \(monitor.model ?? "기본 모델")")
        lines += monitor.limits.map { l in
            "\(l.label): \(String(format: "%.1f", l.percent))%" + (l.resetsAt.map { " · \(Self.resetText($0)) 리셋" } ?? "")
        }
        lines.append("클릭하면 자세히 보기")
        return lines.joined(separator: "\n")
    }

    static func resetText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M/d(E) HH:mm"
        return f.string(from: date)
    }
}
