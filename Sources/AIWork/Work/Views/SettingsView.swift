import AppKit
import SwiftUI

/// 설정 화면. 토큰·API 키는 Keychain 에만 저장되고, 앱은 여기 저장한 값만 쓴다.
struct WorkSettingsView: View {
    @EnvironmentObject private var hub: MCPHub
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var completion: CompletionServer
    @AppStorage(CompletionServer.autoCloseKey) private var autoClose = true
    @AppStorage(ClaudeSessionMonitor.hideWhileBusyKey) private var hideWhileBusy = true
    @AppStorage(ProjectStore.reviewLoopKey) private var reviewLoop = true
    @AppStorage(AIStage.workModelKey) private var workModel = ""
    @AppStorage(CodexCLI.pathKey) private var codexPath = ""
    @AppStorage(CompletionServer.portKey) private var completionPort = Int(CompletionServer.defaultPort)
    @AppStorage(DoorayClient.baseURLKey) private var doorayBase = DoorayClient.defaultBaseURL
    @AppStorage(ClaudeRunner.backendKey) private var backend = ClaudeBackend.cli.rawValue
    @AppStorage(ClaudeCLI.pathKey) private var cliPath = ""
    @AppStorage(ClaudeCLI.modelKey) private var cliModel = ""
    @AppStorage(WorkLauncher.terminalKey) private var terminalApp = WorkLauncher.terminal.rawValue
    @State private var rootPath = ""
    @State private var configPath = ""

    var body: some View {
        Form {
            Section("프로젝트 폴더") {
                HStack {
                    TextField("위치", text: $rootPath)
                    Button("찾아보기…") { if let p = choose(directory: true) { rootPath = p } }
                }
                Button("적용") { store.rootPath = rootPath }
                    .disabled(rootPath == store.rootPath)
            }

            Section("작업 시작") {
                Picker("터미널", selection: $terminalApp) {
                    ForEach(WorkLauncher.Terminal.allCases.filter(\.isInstalled)) { Text($0.label).tag($0.rawValue) }
                }
                Text("문서의 '작업 시작'을 누르면 이 터미널에서 작업 디렉터리로 이동해 claude 를 시작합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("작업 중 터미널") {
                Toggle("작업 중에는 터미널 숨기기 (tterm)", isOn: $hideWhileBusy)
                Text("claude 가 작업 중이면 tterm 창에서 떼어 내 숨기고, 질문·확인을 기다리면 다시 띄웁니다. 숨긴 동안에는 세션 상세에서 진행을 볼 수 있습니다. tterm 의 제어 소켓 detach 명령이 필요합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("단계별 AI") {
                ForEach(AIStage.allCases) { stage in
                    StageAIRow(stage: stage)
                }
                HStack {
                    Text("작업 세션").frame(width: 70, alignment: .leading)
                    Text("Claude Code").foregroundStyle(.secondary).frame(width: 150, alignment: .leading)
                    TextField("", text: $workModel, prompt: Text("모델 — 비우면 Claude 기본"))
                        .labelsHidden()
                }
                TextField("codex 경로", text: $codexPath, prompt: Text("비우면 PATH 에서 찾음"))
                Text("Claude 는 아래 'Claude' 설정으로, Codex 는 로그인된 Codex 계정으로 `codex exec --sandbox read-only` (읽기 전용) 실행합니다. 작업 세션은 터미널 상태 감지·완료 신호 때문에 Claude Code 로만 띄웁니다. 예: Claude 가 작업하고 Codex 가 리뷰.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("코드 리뷰 루프") {
                Toggle("작업이 끝나면 적대적 코드 리뷰 → 지적 반영 반복 (최대 \(ReviewRound.maxRounds)회)", isOn: $reviewLoop)
                Text("리뷰 AI 는 위 '단계별 AI' 의 코드 리뷰에서 고릅니다.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("완료 신호를 받으면 세션을 종료하고, 시작 시점 커밋 대비 변경을 다른 AI (코드 읽기 전용)가 리뷰합니다. 높음·중간 지적이 있으면 같은 세션을 --resume 으로 다시 열어 고치게 합니다. 커밋·푸시는 하지 않으며 세션 상세의 '변경 파일' 탭에서 직접 결정합니다. git 저장소에서만 동작합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("작업 완료 신호") {
                Toggle("완료 신호를 받으면 세션 자동 종료", isOn: $autoClose)
                HStack {
                    TextField("포트", value: $completionPort, format: .number.grouping(.never))
                        .frame(width: 160)
                    Button("다시 열기") { completion.start() }
                    if let port = completion.listeningPort {
                        Text("127.0.0.1:\(String(port)) 에서 대기 중").font(.caption).foregroundStyle(.green)
                    }
                }
                if let error = completion.error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                Text("작업 세션의 claude 는 일을 모두 끝내면 `curl … /done/<세션 ID>` 로 MyDog 에 알립니다. 자동 종료가 켜져 있으면 최종 답변을 마치고 대기 상태가 될 때 claude 를 종료합니다 (기록은 남아 '이어서 열기' 가능). 포트를 바꾸면 그 뒤에 시작한 세션부터 적용됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Dooray") {
                TextField("API 주소", text: $doorayBase)
                SecretField(title: "API 토큰", account: DoorayClient.tokenName)
                Text("Keychain 에 저장됩니다. 토큰은 여기서만 설정합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Claude") {
                Picker("호출 방식", selection: $backend) {
                    ForEach(ClaudeBackend.allCases) { Text($0.label).tag($0.rawValue) }
                }
                if backend == ClaudeBackend.cli.rawValue {
                    TextField("claude 경로", text: $cliPath, prompt: Text("비우면 PATH 에서 찾음"))
                    TextField("모델", text: $cliModel, prompt: Text("비우면 Claude Code 기본 모델"))
                    Text("로그인된 Claude Code 계정으로 실행합니다. 기본 도구(파일·Bash)와 사용자 설정·훅은 끄고 실행하며, 하위 프로세스에는 ANTHROPIC_API_KEY 를 넘기지 않습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    SecretField(title: "Anthropic API 키", account: Keychain.anthropicAPIKey)
                    Text("모델: \(ClaudeClient.model)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section {
                HStack {
                    TextField("mcp.json 경로", text: $configPath)
                    Button("찾아보기…") { if let p = choose(directory: false) { configPath = p } }
                }
                Button("적용하고 다시 연결") {
                    hub.configPath = configPath
                    Task { await hub.reload(); await hub.connectAll() }
                }
                ForEach(hub.requiredSecrets.filter { $0 != DoorayClient.tokenName }, id: \.self) { name in
                    SecretField(title: name, account: name)
                }
            } header: {
                Text("MCP 서버 (선택)")
            } footer: {
                Text("Dooray 외의 데이터가 필요할 때 연결합니다. mcp.json 의 `${이름}` 값은 여기 저장한 값으로 채웁니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 580)
        .frame(minHeight: 520)
        .onAppear {
            rootPath = store.rootPath
            configPath = hub.configPath
        }
    }

    private func choose(directory: Bool) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        panel.canCreateDirectories = directory
        if !directory { panel.allowedContentTypes = [.json] }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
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
                SecureField(placeholder, text: $input).onSubmit(save)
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
        case .keychain: return "저장됨 (변경하려면 새 값 입력)"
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

/// 단계 하나의 AI(Claude/Codex) + 모델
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
        HStack {
            Text(stage.label).frame(width: 70, alignment: .leading)
            Picker("", selection: $provider) {
                ForEach(AIProvider.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 150)
            TextField("", text: $model,
                      prompt: Text(provider == AIProvider.codex.rawValue ? "모델 — 비우면 codex 기본" : "모델 — 비우면 Claude 기본"))
                .labelsHidden()
        }
    }
}
