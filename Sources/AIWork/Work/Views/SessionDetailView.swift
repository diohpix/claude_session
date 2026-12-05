import SwiftUI

/// 작업 세션의 대화 내용 (오른쪽 상세 영역)
struct SessionDetailView: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var monitor: ClaudeSessionMonitor
    let project: Project
    let session: WorkSession

    @State private var messages: [ChatMessage] = []
    @State private var loaded = false
    @State private var error: String?

    private var live: ClaudeSessionMonitor.Live? { monitor.live[session.id] }
    /// 방금 띄워 claude 가 아직 뜨지 않은 세션
    private var starting: Bool {
        live == nil && session.completedAt == nil && session.startedAt > Date().addingTimeInterval(-60)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if loaded && messages.isEmpty {
                ContentUnavailableView("아직 대화 기록이 없습니다", systemImage: "text.bubble")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MessagesView(messages: messages)
                    .id(session.id)
            }
            if live?.status == "busy" {
                Divider()
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("claude 가 작업 중…").foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            } else if live?.status == "waiting" {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(.red)
                    Text("claude 가 입력을 기다립니다" + (live?.waitingFor.map { " (\($0))" } ?? "") + " — 터미널에서 답하세요")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("터미널 보기") { open() }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
        .task(id: session.id) { await load() }
        // 기록 파일이 바뀌면 다시 읽는다 (3초 주기 감시)
        .onChange(of: monitor.activity[session.id]?.lastActivity) { Task { await load() } }
        .onAppear { monitor.watched.insert(session.id) }
        .alert("알림", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("확인") { error = nil }
        } message: { Text(error ?? "") }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Image(systemName: "terminal").font(.title2).foregroundStyle(.secondary)
                Text(session.title).font(.title2.bold()).lineLimit(2).textSelection(.enabled)
                Text(live?.label ?? (starting ? "시작 중" : "종료됨"))
                    .font(.caption.bold())
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(Capsule().fill((live == nil && !starting ? Color.gray : Color.orange).opacity(0.22)))
                Spacer()
                HStack(spacing: 4) {
                    if live != nil {
                        Button(role: .destructive) {
                            monitor.terminate(session.id)
                        } label: {
                            Label("종료", systemImage: "stop.fill").labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.bordered)
                        .fixedSize()
                        .help(live?.status == "busy" ? "작업 중입니다. 지금 종료하면 진행 중인 작업이 중단됩니다." : "claude 세션을 종료합니다 (기록은 남아 이어서 열 수 있음)")
                    }
                    Button {
                        open()
                    } label: {
                        Label(live == nil ? "이어서 열기" : "터미널로 이동",
                              systemImage: live == nil ? "play.fill" : "macwindow")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
                    // 시작 중에 '이어서 열기' 를 누르면 같은 세션이 두 번 뜬다
                    .disabled(starting)
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: session.runFolder).appendingPathComponent(WorkLauncher.promptFile))
                    } label: { Image(systemName: "doc.text") }
                        .buttonStyle(.bordered)
                        .help("작업 지시 열기")
                }
            }
            HStack(spacing: 14) {
                Label(abbreviatePath(session.workDirectory), systemImage: "chevron.left.forwardslash.chevron.right")
                    .lineLimit(1).truncationMode(.middle)
                if let branch = WorkLauncher.gitBranch(of: URL(fileURLWithPath: session.workDirectory)) {
                    Label(branch, systemImage: "arrow.triangle.branch").fixedSize()
                }
                Label(session.startedAt.koShort, systemImage: "clock").fixedSize()
                Text(session.id).font(.caption.monospaced()).textSelection(.enabled).lineLimit(1)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let completedAt = session.completedAt {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("작업 완료 · \(completedAt.koRelative)").font(.callout.bold())
                        if let summary = session.completionSummary {
                            Text(summary).font(.caption).textSelection(.enabled)
                        }
                    }
                    Spacer()
                    if monitor.isClosePending(session.id), live != nil {
                        Text("대기 상태가 되면 종료합니다").font(.caption).foregroundStyle(.secondary)
                        Button("종료 취소") { monitor.cancelClose(session.id) }.controlSize(.small)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.10)))
            }
            let docs = project.documents.filter { session.documentIDs.contains($0.id) }
            if !docs.isEmpty {
                Text("문서: " + docs.map(\.title).joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if let p = store.reviewProgress[session.id] {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(p).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
    }

    private func load() async {
        let id = session.id
        let result = await Task.detached(priority: .userInitiated) { SessionTranscript.messages(sessionID: id) }.value
        messages = result
        loaded = true
    }

    private func open() {
        do {
            if let live {
                try ClaudeSessionMonitor.focusTerminal(pid: live.pid)
                monitor.markShown(session.id)
            } else {
                store.clearWorkSessionCompletion(session.id)
                try WorkLauncher.resume(sessionID: session.id,
                                        workDirectory: URL(fileURLWithPath: session.workDirectory, isDirectory: true),
                                        runFolder: URL(fileURLWithPath: session.runFolder, isDirectory: true),
                                        addDirectory: project.directory)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
