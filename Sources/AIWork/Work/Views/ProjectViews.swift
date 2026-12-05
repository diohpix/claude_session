import SwiftUI

struct ProjectRow: View {
    let project: Project
    let running: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "folder").foregroundStyle(.secondary).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).font(.body.weight(.medium)).lineLimit(1)
                Text(abbreviatePath(project.directory.path))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if running { ProgressView().controlSize(.mini) }
            Text("\(project.documents.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.vertical, 2)
    }
}

struct DoorayStatusRow: View {
    @State private var hasToken = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "d.square.fill").foregroundStyle(.blue)
            Text("Dooray")
            Spacer()
            Image(systemName: "circle.fill")
                .font(.system(size: 7))
                .foregroundStyle(hasToken ? .green : .orange)
            Text(hasToken ? "토큰 있음" : "토큰 없음").font(.caption).foregroundStyle(.secondary)
        }
        .help(hasToken ? "Dooray API 를 직접 호출합니다. 클릭: 설정 열기" : "클릭해서 설정에서 Dooray API 토큰을 입력하세요.")
        .onAppear { hasToken = Placeholder.lookup(DoorayClient.tokenName) != nil }
        .onReceive(NotificationCenter.default.publisher(for: .secretsChanged)) { _ in
            hasToken = Placeholder.lookup(DoorayClient.tokenName) != nil
        }
    }
}

/// 사이드바 하단: Claude · Codex 요금제 한도 사용률
struct UsageSection: View {
    @EnvironmentObject private var usage: UsageMonitors

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            UsageView(monitor: usage.claude, title: "Claude 사용량", icon: "sparkle", tint: .orange,
                      cli: "Claude Code", loginHint: "터미널에서 claude 를 실행해 /login 으로 로그인하세요.")
            UsageView(monitor: usage.codex, title: "Codex 사용량", icon: "chevron.left.forwardslash.chevron.right", tint: .teal,
                      cli: "codex", loginHint: "터미널에서 codex login 으로 ChatGPT 계정에 로그인하세요.")
        }
    }
}

/// 사용량 한 묶음 (클릭하면 새로 고침)
struct UsageView: View {
    @ObservedObject var monitor: UsageMonitor
    let title: String
    let icon: String
    let tint: Color
    let cli: String
    let loginHint: String

    /// 펼쳐 보기 (닫혀 있으면 막대만)
    @AppStorage private var expanded: Bool

    init(monitor: UsageMonitor, title: String, icon: String, tint: Color, cli: String, loginHint: String) {
        self.monitor = monitor
        self.title = title; self.icon = icon; self.tint = tint; self.cli = cli; self.loginHint = loginHint
        _expanded = AppStorage(wrappedValue: false, "usageExpanded.\(cli)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 8)
                    Image(systemName: icon).foregroundStyle(tint).frame(width: 16)
                    if expanded {
                        Text(title)
                        Spacer()
                        if monitor.loading { ProgressView().controlSize(.mini) }
                        loginBadge
                    } else {
                        // 닫혀 있을 때: 아이콘 옆에 모델 이름 (좁으면 모델 이름이 먼저 줄어듦)
                        Text(monitor.model ?? "기본 모델")
                            .font(.caption).lineLimit(1).truncationMode(.tail)
                        compactBars
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Image(systemName: "cpu")
                        Text(monitor.model ?? "기본 모델").lineLimit(1).truncationMode(.middle)
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                    if let error = monitor.error, monitor.limits.isEmpty {
                        Text(error).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    } else {
                        ForEach(monitor.limits) { limit in
                            UsageBar(limit: limit)
                        }
                        if let error = monitor.error {
                            Text(error).font(.caption2).foregroundStyle(.orange).lineLimit(2)
                        }
                    }
                    HStack {
                        Spacer()
                        Button("새로 고침", systemImage: "arrow.clockwise", action: monitor.refresh)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .font(.caption2)
                            .disabled(monitor.loading)
                            .help("지금 새로 고침 (5분마다 자동)")
                    }
                }
                .padding(.leading, 16)
            }
        }
        .help(helpText)
    }

    /// 닫혀 있을 때: 한도별 사용률 % 만 (5시간 10% 주간 7%). 로그인이 안 됐으면 상태 점만.
    @ViewBuilder
    private var compactBars: some View {
        if monitor.limits.isEmpty {
            Spacer()
            if monitor.loading { ProgressView().controlSize(.mini) } else { loginBadge }
        } else {
            // 모델별 한도는 펼쳤을 때만 (닫혀 있을 때는 간단히)
            let shown = monitor.limits.filter { $0.model == nil }
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                ForEach(shown.isEmpty ? monitor.limits : shown) { limit in
                    HStack(spacing: 3) {
                        Text(limit.label).foregroundStyle(.secondary)
                        Text("\(Int(limit.percent.rounded()))%")
                            .monospacedDigit().fontWeight(.semibold)
                            .foregroundStyle(UsageMeter.color(limit.percent))
                    }
                }
            }
            .font(.caption)
            .lineLimit(1)
            .fixedSize()
            .layoutPriority(1)
            .opacity(monitor.error == nil ? 1 : 0.5)
        }
    }

    /// Dooray 줄과 같은 모양: ● 상태
    @ViewBuilder
    private var loginBadge: some View {
        let (color, text): (Color, String) = switch monitor.login {
        case .unknown: (.gray, "확인 중")
        case .loggedOut: (.red, "로그아웃")
        case .expired: (.orange, "토큰 만료")
        case .loggedIn(let plan): (.green, plan.map { $0.capitalized } ?? "로그인")
        }
        Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(color)
        Text(text).font(.caption).foregroundStyle(.secondary)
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
        if let at = monitor.updatedAt { lines.append("확인: \(at.koRelative) · 클릭하면 새로 고침 (5분마다 자동)") }
        return lines.joined(separator: "\n")
    }

    static func resetText(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M/d(E) HH:mm"
        return f.string(from: date)
    }
}

private struct UsageBar: View {
    let limit: UsageMonitor.Limit

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(limit.label).lineLimit(1)
                Spacer()
                Text("\(Int(limit.percent.rounded()))%").monospacedDigit().foregroundStyle(color)
                if let reset = limit.resetsAt {
                    Text("· \(UsageView.resetText(reset))").foregroundStyle(.tertiary)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            UsageMeter(percent: limit.percent)
        }
    }

    private var color: Color { UsageMeter.color(limit.percent) }
}

/// 가는 사용률 막대
struct UsageMeter: View {
    let percent: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(Self.color(percent))
                    .frame(width: max(2, geo.size.width * min(percent, 100) / 100))
            }
        }
        .frame(height: 4)
    }

    static func color(_ percent: Double) -> Color {
        percent >= 90 ? .red : percent >= 70 ? .orange : .green
    }
}

struct NewProjectSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    var onCreate: (UUID) -> Void
    @State private var name = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("새 프로젝트").font(.headline)
            TextField("프로젝트 이름", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(create)
            Text("폴더 위치: \(abbreviatePath(store.rootPath))/\(ProjectStore.sanitize(name.isEmpty ? "이름" : name))")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("만들기", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func create() {
        do {
            let id = try store.createProject(name: name)
            onCreate(id)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct RenameProjectSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var monitor: ClaudeSessionMonitor
    @Environment(\.dismiss) private var dismiss
    let project: Project
    @State private var name = ""
    @State private var renameFolder = true
    @State private var error: String?

    private var liveSessions: Int {
        (project.workSessions ?? []).filter { monitor.live[$0.id] != nil }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("프로젝트 이름 변경").font(.headline)
            TextField("프로젝트 이름", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(rename)
            Toggle("폴더 이름도 바꾸기", isOn: $renameFolder)
            Group {
                if renameFolder {
                    Text("폴더: \(project.directory.lastPathComponent) → \(ProjectStore.sanitize(name.trimmingCharacters(in: .whitespaces)))")
                } else {
                    Text("폴더는 그대로: \(abbreviatePath(project.directory.path))")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
            if renameFolder && liveSessions > 0 {
                Label("진행 중인 작업 세션 \(liveSessions)개는 이전 폴더 경로로 실행 중입니다. 폴더를 바꾸면 그 세션에서는 문서 폴더를 찾지 못합니다.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("변경", action: rename)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { name = project.name }
    }

    private func rename() {
        do {
            try store.renameProject(project.id, to: name, renameFolder: renameFolder)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension Notification.Name {
    static let secretsChanged = Notification.Name("MyDog.secretsChanged")
}
