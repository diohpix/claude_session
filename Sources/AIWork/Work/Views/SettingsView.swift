import AppKit
import SwiftUI

/// 설정 창: 일반 · 작업 · AI · 연결. 탭마다 폭이 같아 창 크기가 출렁이지 않는다.
/// 토큰·API 키는 Keychain 에만 저장한다.
struct AppSettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsTab()
                .tabItem { Label("일반", systemImage: "gearshape") }
            WorkSettingsTab()
                .tabItem { Label("작업", systemImage: "hammer") }
            AISettingsTab()
                .tabItem { Label("AI", systemImage: "sparkles") }
            ConnectionSettingsTab()
                .tabItem { Label("연결", systemImage: "link") }
        }
        .frame(width: 620)
    }
}

/// 탭 하나의 공통 모양
private struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form { content }
            .formStyle(.grouped)
            .frame(minHeight: 420)
    }
}

/// 섹션 아래 짧은 설명
private struct Footnote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}

// MARK: - 일반

private struct GeneralSettingsTab: View {
    @EnvironmentObject private var store: ProjectStore
    @AppStorage(Notifier.enabledKey) private var notifyOnIdle = true
    @AppStorage("terminal") private var resumeTerminal = TerminalApp.defaultApp.rawValue
    @AppStorage(WorkLauncher.terminalKey) private var workTerminal = WorkLauncher.terminal.rawValue
    @State private var rootPath = ""

    var body: some View {
        SettingsPage {
            Section {
                Toggle("세션이 작업을 마치거나 답을 기다리면 알림", isOn: $notifyOnIdle)
            } header: {
                Text("알림")
            } footer: {
                Footnote("밖에서 띄운 Claude·Codex 세션에 적용됩니다. 작업 세션(완료 · 리뷰 · 입력 필요)은 항상 알립니다.")
            }

            Section {
                Picker("세션 이어 열기", selection: $resumeTerminal) {
                    ForEach(TerminalApp.allCases) { Text($0.title).tag($0.rawValue) }
                }
                Picker("작업 세션 시작", selection: $workTerminal) {
                    ForEach(WorkLauncher.Terminal.allCases.filter(\.isInstalled)) { Text($0.label).tag($0.rawValue) }
                }
            } header: {
                Text("터미널")
            } footer: {
                Footnote("tterm 이면 터미널로 이동할 때 그 창·탭까지 고르고, 작업 중에는 터미널을 숨길 수 있습니다.")
            }

            Section {
                LabeledContent("위치") {
                    HStack {
                        TextField("", text: $rootPath).labelsHidden()
                        Button("찾아보기…") { if let p = chooseFolder() { rootPath = p } }
                    }
                }
                HStack {
                    Spacer()
                    Button("적용") { store.rootPath = rootPath }
                        .disabled(rootPath == store.rootPath)
                }
            } header: {
                Text("프로젝트 폴더")
            } footer: {
                Footnote("프로젝트마다 이 아래에 폴더를 만들어 문서 · 계획 · 작업 기록을 둡니다.")
            }
        }
        .onAppear { rootPath = store.rootPath }
    }
}

// MARK: - 작업

private struct WorkSettingsTab: View {
    @EnvironmentObject private var completion: CompletionServer
    @AppStorage(ClaudeSessionMonitor.hideWhileBusyKey) private var hideWhileBusy = true
    @AppStorage(CompletionServer.autoCloseKey) private var autoClose = true
    @AppStorage(ProjectStore.reviewLoopKey) private var reviewLoop = true
    @AppStorage(CompletionServer.portKey) private var completionPort = Int(CompletionServer.defaultPort)

    var body: some View {
        SettingsPage {
            Section {
                Toggle("작업 중에는 터미널 숨기기 (tterm)", isOn: $hideWhileBusy)
            } header: {
                Text("작업 세션")
            } footer: {
                Footnote("claude 가 작업 중이면 tterm 창에서 떼어 내고, 답을 기다리면 다시 띄웁니다. 진행은 앱의 세션 상세에서 봅니다.")
            }

            Section {
                Toggle("완료 신호를 받으면 세션 자동 종료", isOn: $autoClose)
                LabeledContent("포트") {
                    HStack(spacing: 8) {
                        TextField("", value: $completionPort, format: .number.grouping(.never))
                            .labelsHidden()
                            .frame(width: 80)
                        Button("다시 열기") { completion.start() }
                        Spacer()
                        statusLabel
                    }
                }
            } header: {
                Text("완료 신호")
            } footer: {
                Footnote("claude 가 일을 끝내면 127.0.0.1 의 이 포트로 알립니다. 최종 답변 뒤 대기 상태가 되면 종료하고, tterm 이면 터미널도 닫힙니다. 포트 변경은 그 뒤에 시작한 세션부터 적용됩니다.")
            }

            Section {
                Toggle("작업이 끝나면 코드 리뷰 → 지적 반영 반복 (최대 \(ReviewRound.maxRounds)회)", isOn: $reviewLoop)
            } header: {
                Text("코드 리뷰 루프")
            } footer: {
                Footnote("시작 시점 커밋 대비 변경을 다른 AI 가 읽기 전용으로 리뷰하고, 높음·중간 지적이 있으면 같은 세션을 다시 열어 고치게 합니다. 리뷰 AI 는 AI 탭에서 고릅니다. git 저장소에서만 동작하고, 커밋·푸시는 결과 화면에서 직접 합니다.")
            }
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        if let port = completion.listeningPort {
            Label("\(String(port)) 에서 대기 중", systemImage: "circle.fill")
                .labelStyle(StatusDotLabelStyle(color: .green))
        } else if let error = completion.error {
            Label(error, systemImage: "circle.fill")
                .labelStyle(StatusDotLabelStyle(color: .red))
                .lineLimit(2)
        } else {
            Label("꺼짐", systemImage: "circle.fill")
                .labelStyle(StatusDotLabelStyle(color: .gray))
        }
    }
}

/// ● 상태 글자
private struct StatusDotLabelStyle: LabelStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            configuration.title.font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - AI

private struct AISettingsTab: View {
    @AppStorage(AIStage.workModelKey) private var workModel = ""
    @AppStorage(ClaudeCLI.pathKey) private var cliPath = ""
    @AppStorage(ClaudeCLI.modelKey) private var cliModel = ""
    @AppStorage(CodexCLI.pathKey) private var codexPath = ""

    var body: some View {
        SettingsPage {
            Section {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("단계").font(.caption).foregroundStyle(.secondary)
                        Text("AI").font(.caption).foregroundStyle(.secondary)
                        Text("모델").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(AIStage.allCases) { stage in
                        StageAIRow(stage: stage)
                    }
                    GridRow {
                        Text("작업 세션")
                        Text("Claude Code").foregroundStyle(.secondary)
                        TextField("", text: $workModel, prompt: Text("비우면 Claude 기본"))
                            .labelsHidden()
                    }
                }
            } header: {
                Text("단계별 AI")
            } footer: {
                Footnote("예: Claude 가 작업하고 Codex 가 리뷰. Codex 는 읽기 전용(codex exec --sandbox read-only)으로 실행합니다. 작업 세션은 상태 감지·완료 신호 때문에 Claude Code 로만 띄웁니다.")
            }

            Section {
                TextField("claude 경로", text: $cliPath, prompt: Text("비우면 PATH 에서 찾음"))
                TextField("기본 모델", text: $cliModel, prompt: Text("비우면 Claude Code 기본 모델"))
            } header: {
                Text("Claude")
            } footer: {
                Footnote("로그인된 Claude Code 계정으로 claude -p 를 실행합니다. 파일·Bash 도구와 사용자 설정·훅은 끄고, ANTHROPIC_API_KEY 는 넘기지 않습니다.")
            }

            Section {
                TextField("codex 경로", text: $codexPath, prompt: Text("비우면 PATH 에서 찾음"))
            } header: {
                Text("Codex")
            } footer: {
                Footnote("로그인된 Codex 계정으로 실행합니다.")
            }
        }
    }
}

// MARK: - 연결

private struct ConnectionSettingsTab: View {
    @AppStorage(DoorayClient.baseURLKey) private var doorayBase = DoorayClient.defaultBaseURL
    @EnvironmentObject private var projects: ProjectStore
    @State private var servers: [String] = []
    @State private var connectors: [String] = []
    @State private var trusted = false
    @State private var trustError: String?
    @State private var refreshing = false

    var body: some View {
        SettingsPage {
            Section {
                TextField("API 주소", text: $doorayBase)
                SecretField(title: "API 토큰", account: DoorayClient.tokenName)
            } header: {
                Text("Dooray")
            } footer: {
                Footnote("위키·업무 문서를 Dooray API 로 직접 가져옵니다. 토큰은 Keychain 에 저장됩니다.")
            }

            Section {
                LabeledContent("프로젝트 폴더 신뢰") {
                    HStack(spacing: 8) {
                        Image(systemName: "circle.fill").font(.system(size: 7))
                            .foregroundStyle(trusted ? .green : .orange)
                        Text(trusted ? "신뢰함" : "신뢰 안 함").foregroundStyle(.secondary)
                        if !trusted {
                            Button("신뢰하기…") {
                                do { try WorkLauncher.trust(directory: projects.rootURL) }
                                catch { trustError = error.localizedDescription }
                            }
                        }
                    }
                }
                if let trustError {
                    Text(trustError).font(.caption).foregroundStyle(.red)
                }
                LabeledContent("사용자 범위 서버") {
                    Text(servers.isEmpty ? "없음" : servers.joined(separator: ", "))
                        .foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }
                LabeledContent("claude.ai 커넥터") {
                    HStack(spacing: 6) {
                        if refreshing { ProgressView().controlSize(.mini) }
                        Text(connectors.isEmpty ? (refreshing ? "확인 중" : "없음")
                             : connectors.map { $0.replacingOccurrences(of: "claude.ai ", with: "") }.joined(separator: ", "))
                            .foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    }
                }
            } header: {
                HStack {
                    Text("MCP 서버 (Claude Code)")
                    Spacer()
                    Button("새로 고침", systemImage: "arrow.clockwise") { refresh(connectors: true) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(refreshing)
                }
            } footer: {
                Footnote("Dooray 가 아닌 문서를 가져오거나 문서에 이어서 질문할 때 Claude Code 에 등록된 MCP 서버를 씁니다: 사용자 범위 서버(claude mcp add --scope user <이름> …)와 연결된 claude.ai 커넥터. Claude Code 는 신뢰한 폴더에서만 MCP 서버를 띄우므로 프로젝트 폴더를 한 번 신뢰해 두어야 합니다.")
            }
        }
        .onAppear { refresh(connectors: false) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh(connectors: false)
        }
    }

    private func refresh(connectors check: Bool) {
        servers = ClaudeMCPServers.userScoped()
        connectors = ClaudeMCPServers.connectors
        trusted = ClaudeMCPServers.isTrusted(projects.rootURL)
        if trusted { trustError = nil }
        guard check || connectors.isEmpty else { return }
        refreshing = true
        Task {
            await ClaudeMCPServers.refreshConnectors()
            connectors = ClaudeMCPServers.connectors
            refreshing = false
        }
    }
}

private func chooseFolder() -> String? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    return panel.runModal() == .OK ? panel.url?.path : nil
}

/// 값을 화면에 다시 표시하지 않는 비밀값 입력 칸.
struct SecretField: View {
    let title: String
    let account: String
    @State private var input = ""
    @State private var state: Source = .none

    enum Source { case none, keychain }

    var body: some View {
        LabeledContent(title) {
            HStack {
                // Form 안에서는 제목이 라벨로 그려지고 칸에 테두리가 없어, prompt 와 테두리를 직접 준다.
                SecureField(title, text: $input, prompt: Text(placeholder))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button("저장", action: save).disabled(input.isEmpty)
                if state == .keychain {
                    Button("삭제", role: .destructive) {
                        Keychain.delete(account: account)
                        refresh()
                    }
                }
            }
        }
        .onAppear(perform: refresh)
    }

    private var placeholder: String {
        switch state {
        case .keychain: return "저장됨 · 새 값 입력"
        case .none: return "입력"
        }
    }

    private func refresh() {
        state = Keychain.has(account: account) ? .keychain : .none
    }

    private func save() {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        Keychain.set(value, account: account)
        input = ""
        refresh()
        NotificationCenter.default.post(name: .secretsChanged, object: nil)
    }
}

/// 단계 하나의 AI(Claude/Codex) + 모델 (Grid 의 한 줄)
private struct StageAIRow: View {
    let stage: AIStage
    @AppStorage private var provider: String
    @AppStorage private var model: String

    init(stage: AIStage) {
        self.stage = stage
        _provider = AppStorage(wrappedValue: AIProvider.claude.rawValue, stage.providerKey)
        _model = AppStorage(wrappedValue: "", stage.modelKey)
    }

    var body: some View {
        GridRow {
            Text(stage.label)
            Picker("", selection: $provider) {
                ForEach(AIProvider.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            TextField("", text: $model,
                      prompt: Text(provider == AIProvider.codex.rawValue ? "비우면 codex 기본" : "비우면 Claude 기본"))
                .labelsHidden()
        }
    }
}
