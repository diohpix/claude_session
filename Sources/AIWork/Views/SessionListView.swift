import SwiftUI

struct SessionListView: View {
    @Environment(SessionStore.self) private var store
    let sessions: [SessionSummary]
    @Binding var selection: Set<SessionSummary.ID>

    var body: some View {
        Group {
            if store.isLoading {
                ProgressView("세션을 읽는 중…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if sessions.isEmpty {
                ContentUnavailableView("세션이 없습니다", systemImage: "magnifyingglass")
            } else {
                List(sessions, selection: $selection) { session in
                    SessionRow(session: session, live: store.live[session.sessionId])
                        // 목록은 한 번 잰 행 높이를 다시 재지 않으므로, 줄 구성이 바뀌면 행을 새로 만든다
                        .id(SessionRow.layoutKey(session, live: store.live[session.sessionId]))
                }
                .listStyle(.inset)
                // 막 생긴 행이 한 줄 높이로 잡혀 폴더·브랜치 줄이 잘리지 않도록 두 줄 높이를 보장한다
                .environment(\.defaultMinListRowHeight, 44)
                .contextMenu(forSelectionType: SessionSummary.ID.self) { ids in
                    let picked = sessions.filter { ids.contains($0.id) }
                    if picked.count == 1, let session = picked.first {
                        SessionActions(session: session, live: store.live[session.sessionId])
                    } else if !picked.isEmpty {
                        let deletable = store.deletable(picked)
                        Button("\(deletable.count)개 세션을 휴지통으로 이동", systemImage: "trash", role: .destructive) {
                            store.pendingDelete = deletable
                        }
                        .disabled(deletable.isEmpty)
                    }
                }
                .onDeleteCommand {
                    let deletable = store.deletable(sessions.filter { selection.contains($0.id) })
                    if !deletable.isEmpty { store.pendingDelete = deletable }
                }
            }
        }
        .navigationSubtitle("\(sessions.count)개 세션")
    }
}

private struct SessionRow: View {
    let session: SessionSummary
    let live: LiveSession?

    /// 행 높이에 영향을 주는 구성 (부제 유무, 브랜치 유무, 열림 여부)
    static func layoutKey(_ session: SessionSummary, live: LiveSession?) -> String {
        let hasPrompt = session.title != nil && session.firstPrompt != nil && session.firstPrompt != session.title
        return "\(session.id)|\(hasPrompt)|\(session.gitBranch != nil)|\(live != nil)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if let live {
                    StatusBadge(live: live)
                }
                Text(session.displayTitle)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if live != nil { LevelBadge(level: .of(live)) }
                SourceBadge(source: session.source)
            }
            if let title = session.title, let prompt = session.firstPrompt, prompt != title {
                Text(prompt)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack(spacing: 6) {
                Label(session.projectName, systemImage: "folder")
                    .lineLimit(1)
                if let branch = session.gitBranch {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(session.modifiedAt.formatted(.relative(presentation: .named)))
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
    }
}

/// 도구의 고유 아이콘. 이 Mac에 설치된 Claude / Codex 앱의 아이콘을 빌려 쓰고,
/// 앱이 없으면 빌드 때 번들에 담아 둔 아이콘을, 그것도 없으면 기호를 쓴다.
struct SourceIcon: View {
    let source: SessionSource
    var size: CGFloat = 16

    @MainActor private static var cache: [SessionSource: NSImage?] = [:]

    @MainActor static func appIcon(for source: SessionSource) -> NSImage? {
        if let cached = cache[source] { return cached }
        let bundleIDs: [String]
        switch source {
        case .claude: bundleIDs = ["com.anthropic.claudefordesktop"]
        case .codex: bundleIDs = ["com.openai.codex", "com.openai.chat"]
        }
        let installed = bundleIDs.lazy
            .compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            .first
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
        let icon = installed ?? Bundle.main.image(forResource: "source-\(source.rawValue)")
        cache[source] = icon
        return icon
    }

    var body: some View {
        if let icon = Self.appIcon(for: source) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            Image(systemName: Self.symbolName(for: source))
                .frame(width: size, height: size)
        }
    }

    static func symbolName(for source: SessionSource) -> String {
        source == .claude ? "sparkle" : "chevron.left.forwardslash.chevron.right"
    }

    /// 대화 헤더처럼 NSImage가 필요한 곳에서 쓰는 아이콘. 앱 아이콘이 없으면 기호 이미지를 돌려준다.
    @MainActor static func image(for source: SessionSource) -> NSImage? {
        appIcon(for: source)
            ?? NSImage(systemSymbolName: symbolName(for: source), accessibilityDescription: source.title)
    }
}

/// 세션을 만든 도구(Claude / Codex) 표시. 아이콘만 보이고 이름은 툴팁으로 나온다.
struct SourceBadge: View {
    let source: SessionSource

    var body: some View {
        SourceIcon(source: source, size: 16)
            .help(source.title)
            .accessibilityLabel(source.title)
    }
}

/// 세션 관리 수준 (관찰 / 개입 / 관리).
struct LevelBadge: View {
    let level: ManagementLevel

    var body: some View {
        Text(level.title)
            .font(.caption2.weight(.medium))
            .foregroundStyle(level == .watch ? .secondary : .primary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(.quaternary))
            .help(level.help)
    }
}

/// 열린 세션의 상태와 세션을 띄운 프로그램. 터미널 창에 붙어 있지 않은 세션은 "분리됨"으로 흐리게 보인다.
struct StatusBadge: View {
    let live: LiveSession
    /// 아이콘 옆에 호스트 이름까지 쓴다 (상세 화면 헤더).
    var showsHostName = false

    private var color: Color {
        if live.isDetached { return .gray }
        switch live.status {
        case "busy": return .orange
        case "shell": return .blue
        case "waiting": return .red
        default: return .green
        }
    }

    private var label: String {
        live.isDetached ? "\(live.statusLabel) · 분리됨" : live.statusLabel
    }

    private var helpText: String {
        let session = "세션 PID \(live.pid)" + (live.name.isEmpty ? "" : " · \(live.name)")
        guard let host = live.host else {
            return "터미널 창 없이 실행 중 (띄운 프로그램을 찾지 못함)\n\(session)"
        }
        if host.isDetached {
            return "\(host.name)(PID \(host.pid)) 안에서 실행 중 · 열려 있는 터미널 창이 없을 수 있습니다\n\(session)"
        }
        return "\(host.name)에서 실행 중\n\(session)"
    }

    var body: some View {
        HStack(spacing: 4) {
            if live.isDetached {
                Circle().strokeBorder(color, lineWidth: 1.5).frame(width: 7, height: 7)
            } else {
                Circle().fill(color).frame(width: 7, height: 7)
            }
            Text(label)
                .font(.caption2.weight(.medium))
            if let host = live.host {
                HostIcon(host: host, size: 12)
                if showsHostName {
                    Text(host.name)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.15), in: Capsule())
        .help(helpText)
    }
}

/// 열린 세션이 셸에서 실행 중인 명령과 경과 시간, 그 아래에서 돌고 있는 프로그램 (대화 화면 위쪽).
struct ShellActivityView: View {
    let live: LiveSession

    var body: some View {
        // 경과 시간이 매초 바뀌도록 1초마다 다시 그린다.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            fullBody(now: context.date)
        }
    }

    private func fullBody(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(live.commands) { cmd in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: cmd.isBackground ? "terminal.fill" : "terminal")
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(cmd.displayText)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            if cmd.isBackground {
                                Text("백그라운드")
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.blue.opacity(0.15), in: Capsule())
                            }
                        }
                        if !cmd.description.isEmpty {
                            Text(TranscriptParser.oneLine(cmd.command, limit: 300))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if let out = cmd.lastOutputLine {
                            Text("› " + out)
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary.opacity(0.75))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .help(live.source == .codex
                                      ? "Codex가 마지막으로 확인한 출력 (Codex가 다시 확인할 때 바뀝니다)"
                                      : "출력 마지막 줄 · \(cmd.outputPath ?? "")")
                        }
                    }
                    Spacer(minLength: 8)
                    if let started = cmd.startedAt {
                        Label(Self.elapsed(since: started, now: now), systemImage: "timer")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .help(cmd.command)
            }
            if !live.processes.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "gearshape.2")
                    Text(processSummary(now: now))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(live.processes.map { "\($0.name) (PID \($0.pid))" }.joined(separator: "\n"))
            }
        }
        .padding(8)
        .background(Color.blue.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
    }

    private func processSummary(now: Date) -> String {
        let shown = live.processes.suffix(3).map { p -> String in
            guard let started = p.startedAt else { return p.name }
            return "\(p.name) \(Self.elapsed(since: started, now: now))"
        }
        let hidden = live.processes.count - shown.count
        return "실행 중: " + shown.joined(separator: ", ") + (hidden > 0 ? " 외 \(hidden)개" : "")
    }

    static func elapsed(since start: Date, now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}

/// 세션을 띄운 프로그램의 아이콘. 앱 번들이 있으면 그 아이콘, 없으면 터미널 기호.
struct HostIcon: View {
    let host: SessionHost
    var size: CGFloat = 12

    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor private static func icon(for bundlePath: String) -> NSImage {
        if let cached = cache[bundlePath] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: bundlePath)
        cache[bundlePath] = icon
        return icon
    }

    var body: some View {
        Group {
            if let path = host.bundlePath {
                Image(nsImage: Self.icon(for: path))
                    .resizable()
                    .interpolation(.high)
            } else {
                Image(systemName: "terminal")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .opacity(host.isDetached ? 0.6 : 1)
    }
}

/// 목록의 컨텍스트 메뉴와 상세 화면이 함께 쓰는 동작들.
struct SessionActions: View {
    @Environment(SessionStore.self) private var store
    let session: SessionSummary
    let live: LiveSession?
    /// 아이콘만 보이는 상세 화면 버튼줄. "이어 열기 명령 복사" 를 터미널 버튼의 ▾ 메뉴 안에 넣는다.
    /// (상세 화면의 복사 아이콘은 대화 내용을 마크다운으로 복사하는 버튼이다.)
    var compact = false
    @AppStorage("terminal") private var terminal = TerminalApp.defaultApp.rawValue

    private var isLive: Bool { live != nil }

    var body: some View {
        if compact {
            Menu {
                if !isLive {
                    Button("tterm에서 detach로 열기", systemImage: "rectangle.portrait.and.arrow.right") {
                        openDetached()
                    }
                    .disabled(!canOpenTerminal)
                    .help("창 없이 tterm에서 세션을 이어 엽니다. 보려면 '터미널로 이동'을 누르세요.")
                }
                copyResumeCommand
            } label: {
                terminalLabel
            } primaryAction: {
                openTerminal()
            }
            .menuStyle(.button)
            .fixedSize()
            .disabled(!canOpenTerminal)
            .help(terminalHelp + (isLive ? " · ▾ 이어 열기 명령 복사" : " · ▾ detach로 열기, 이어 열기 명령 복사"))
        } else {
            Button(action: openTerminal) { terminalLabel }
                .disabled(!canOpenTerminal)
                .help(terminalHelp)
            copyResumeCommand
        }

        Button("Finder에서 폴더 열기", systemImage: "folder") {
            if let cwd = session.cwd { TerminalLauncher.revealInFinder(cwd) }
        }
        .disabled(session.cwd == nil)

        Divider()

        Button("휴지통으로 이동", systemImage: "trash", role: .destructive) {
            store.pendingDelete = [session]
        }
        .disabled(isLive || session.fileURL == nil)
        .help(isLive ? "실행 중인 세션은 삭제할 수 없습니다" : "세션 기록을 휴지통으로 옮깁니다")
    }

    private var terminalLabel: some View {
        Label(isLive ? "터미널로 이동" : "터미널에서 이어 열기", systemImage: "terminal")
    }

    private var terminalHelp: String {
        guard let live else { return "새 터미널 창에서 이 세션을 다시 엽니다" }
        if live.isDetached {
            return "\(live.host?.name ?? "터미널 창 밖")에서 실행 중이라 앞으로 가져올 창이 없을 수 있습니다"
        }
        return "이 세션이 열려 있는 \(live.host?.name ?? "터미널 앱")을 앞으로 가져옵니다"
    }

    private var canOpenTerminal: Bool {
        isLive || (session.cwd != nil && session.fileURL != nil)
    }

    private var copyResumeCommand: some View {
        Button("이어 열기 명령 복사", systemImage: "terminal") {
            if let cmd = session.resumeCommand { TerminalLauncher.copyToClipboard(cmd) }
        }
        .disabled(session.resumeCommand == nil)
    }

    private func openDetached() {
        do {
            try TerminalLauncher.resumeDetached(session)
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }

    private func openTerminal() {
        do {
            if let live {
                try TerminalLauncher.focusTerminal(of: live.pid)
            } else {
                try TerminalLauncher.resume(session, in: TerminalApp(rawValue: terminal) ?? .defaultApp)
            }
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }
}
