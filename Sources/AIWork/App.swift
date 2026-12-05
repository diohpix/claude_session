import AppKit
import Combine
import SwiftUI

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--dump") {
            dump()
            return
        }
        if CommandLine.arguments.contains("--completion-check") {
            // 완료 신호 포트를 열 수 있는지 확인한다 (점검용).
            MainActor.assumeIsolated {
                let server = CompletionServer()
                server.start()
                RunLoop.main.run(until: Date().addingTimeInterval(1.5))
                print("포트 \(CompletionServer.port): " + (server.listeningPort != nil ? "열림" : "닫힘 \(server.error ?? "")"))
            }
            return
        }
        if CommandLine.arguments.contains("--mcp-check") {
            // claude -p 에 허용할 MCP 서버와 프로젝트 폴더 신뢰 여부 (점검용)
            MainActor.assumeIsolated {
                var done = false
                Task { await ClaudeMCPServers.refreshConnectors(); done = true }
                while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
                let root = URL(fileURLWithPath: (ProjectStore.defaultRoot as NSString).expandingTildeInPath)
                print("사용자 범위: \(ClaudeMCPServers.userScoped())")
                print("커넥터: \(ClaudeMCPServers.connectors)")
                print("허용 이름: \(ClaudeMCPServers.allowedServerNames())")
                print("신뢰(\(root.path)): \(ClaudeMCPServers.isTrusted(root))")
            }
            return
        }
        if CommandLine.arguments.contains("--notify-check") {
            Notifier.shared.check()
            return
        }
        AIWorkApp.main()
    }

    /// 화면 없이 스캔 결과만 출력한다 (점검용).
    private static func dump() {
        let summaries = Scanner.scanAll(cache: [:])
        let live = Scanner.attachShellActivity(Scanner.allLiveSessions(summaries: summaries), summaries: summaries)
        let merged = Scanner.merge(summaries, live: live)
        let projects = Set(merged.map(\.projectDir))
        let codex = merged.filter { $0.source == .codex }
        print("프로젝트 \(projects.count) / 세션 \(merged.count) (Claude \(merged.count - codex.count), Codex \(codex.count)) / 열린 세션 \(live.count)")
        for s in merged.prefix(15) {
            let mark = live[s.sessionId].map { "[\($0.name) \($0.status) @\($0.host?.name ?? "?")\($0.isDetached ? " 분리됨" : "")]" } ?? ""
            print("- \(s.modifiedAt.formatted(date: .numeric, time: .shortened))  [\(s.source.title)] \(s.projectName)  \(mark) \(s.displayTitle.prefix(60))")
        }
        for l in live.values where !l.commands.isEmpty {
            print("셸 실행 중 [\(l.source.title) \(l.name.isEmpty ? l.sessionId : l.name) \(l.status)]")
            for c in l.commands {
                let secs = c.startedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1
                print("  명령\(c.isBackground ? "(백그라운드)" : ""): \(c.displayText) (\(secs)초째)")
                if let out = c.lastOutputLine { print("    출력: \(out)") }
            }
            for p in l.processes { print("  프로세스: \(p.name) PID \(p.pid)") }
        }
        if let first = merged.first(where: { $0.fileURL != nil }) {
            let msgs = first.loadMessages()
            print("첫 세션 대화 메시지 수: \(msgs.count)")
        }
        if let first = codex.first, first.fileURL != nil {
            let msgs = first.loadMessages()
            let tools = msgs.reduce(0) { $0 + $1.tools.count }
            print("최근 Codex 세션: 프로젝트 \(first.projectName) / 브랜치 \(first.gitBranch ?? "-") / 제목 \(first.title == nil ? "없음" : "있음") / 메시지 \(msgs.count) / 도구 호출 \(tools)")
            print("  \(first.resumeCommand ?? "(이어 열기 불가)")")
        }
    }
}

struct AIWorkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let services = AppServices.shared
    /// 이 Mac의 모든 Claude·Codex 세션 (관찰)
    private var store: SessionStore { services.store }
    @ObservedObject private var projects = AppServices.shared.projects
    @ObservedObject private var monitor = AppServices.shared.monitor
    @ObservedObject private var completion = AppServices.shared.completion
    @ObservedObject private var usage = AppServices.shared.usage

    var body: some Scene {
        WindowGroup("AI Work", id: MainWindow.id) {
            ContentView()
                .background(MainWindow.Capture())
                .environment(store)
                .environmentObject(projects)
                .environmentObject(monitor)
                .environmentObject(completion)
                .environmentObject(usage)
                .frame(minWidth: 1000, minHeight: 600)
        }
        .defaultSize(width: 1280, height: 780)
        .commands {
            CommandGroup(after: .appInfo) {
                LicensesMenuItem()
            }
        }

        Window("오픈소스 라이선스", id: LicensesView.windowID) {
            LicensesView()
        }
        .defaultSize(width: 620, height: 520)
        .windowResizability(.contentMinSize)

        Settings {
            AppSettingsView()
                .environmentObject(projects)
                .environmentObject(completion)
        }
    }
}

private struct LicensesMenuItem: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("오픈소스 라이선스…") { openWindow(id: LicensesView.windowID) }
    }
}

/// 앱이 사용하는 오픈소스 목록과 라이선스 (`Resources/ThirdPartyLicenses.txt`).
struct LicensesView: View {
    static let windowID = "licenses"

    private let text: String = {
        guard let url = Bundle.main.url(forResource: "ThirdPartyLicenses", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "라이선스 파일을 찾지 못했습니다. build-app.sh 로 만든 앱에서 확인해 주세요."
        }
        return text
    }()

    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
        }
        .frame(minWidth: 480, minHeight: 320)
    }
}

/// 창과 상관없이 앱이 켜져 있는 동안 도는 것들 (세션 감시, 완료 신호 서버, 사용량).
@MainActor
final class AppServices {
    static let shared = AppServices()

    let store = SessionStore()
    /// 프로젝트·문서·계획·작업 세션 
    let projects = ProjectStore()
    /// 작업 세션의 자동 종료·터미널 숨기기·입력 필요 감지
    let monitor = ClaudeSessionMonitor()
    let completion = CompletionServer()
    let usage = UsageMonitors()
    private var started = false
    private var subscription: AnyCancellable?

    func start() {
        guard !started else { return }
        started = true
        store.start()
        usage.start()
        subscription = projects.$projects.sink { [monitor] list in
            let sessions = list.flatMap { $0.workSessions ?? [] }
            monitor.managed = Set(sessions.map(\.id))
            monitor.completed = Set(sessions.filter { $0.completedAt != nil }.map(\.id))
            ManagedSessions.ids = Set(sessions.map(\.id))
        }
        startCompletionServer()
        // 연결된 claude.ai 커넥터 이름을 미리 확인해 둔다 (claude mcp list, 수 초)
        Task { await ClaudeMCPServers.refreshConnectors() }
    }

    /// 작업 세션의 완료 신호를 받으면: 기록 → 알림 → (설정에 따라) 대기 상태가 될 때 종료
    private func startCompletionServer() {
        let store = self.projects, monitor = self.monitor
        completion.onDone = { sessionID, summary in
            guard store.markWorkSessionCompleted(sessionID, summary: summary) else { return false }
            let session = store.workSession(sessionID)
            let autoClose = CompletionServer.autoClose
            Notifier.post(title: "작업 완료 — \(session?.title ?? "작업 세션")",
                          body: (summary.isEmpty ? "claude 가 작업을 마쳤습니다." : summary)
                              + (ProjectStore.reviewLoopEnabled && session?.baseRef != nil ? "\n코드 리뷰를 시작합니다."
                                 : autoClose ? "\n세션을 종료합니다." : ""))
            // 리뷰 루프가 켜져 있으면 리뷰·재작업(--resume)을 위해 항상 종료한다
            let review = ProjectStore.reviewLoopEnabled && session?.baseRef != nil
            if autoClose || review { monitor.closeWhenIdle(sessionID) }
            return true
        }
        monitor.onClosedAfterDone = { sessionID in store.reviewAfterDone(sessionID) }
        monitor.onNeedsInput = { sessionID, reason in
            let title = store.workSession(sessionID)?.title ?? "작업 세션"
            let why = reason.map { " (\($0))" } ?? ""
            Notifier.post(title: "입력이 필요합니다 — \(title)",
                          body: "claude 가 질문이나 확인을 기다립니다\(why). 터미널을 띄웠습니다.")
        }
        completion.start()
    }
}

/// 주 창을 닫은 뒤에도 다시 열 수 있게 `openWindow` 를 붙잡아 둔다.
@MainActor
enum MainWindow {
    static let id = "main"
    fileprivate static var open: OpenWindowAction?

    struct Capture: View {
        @Environment(\.openWindow) private var openWindow
        var body: some View {
            Color.clear.onAppear { MainWindow.open = openWindow }
        }
    }

    /// 보이는 주 창이 있으면 앞으로 가져오고, 없으면 새로 연다.
    static func show() {
        let windows = NSApp.windows.filter { $0.canBecomeMain && !($0 is NSPanel) }
        if let w = windows.first(where: { $0.isVisible || $0.isMiniaturized }) {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
        } else {
            open?(id: id)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // `swift run` 으로 실행해도 일반 앱처럼 Dock/메뉴 막대에 나타나게 한다.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        AppServices.shared.start()
    }

    /// 창을 모두 닫은 뒤 Dock 아이콘을 누르면 주 창을 다시 연다.
    /// (알림 창(NSPanel) 때문에 hasVisibleWindows 가 참이어도 주 창이 없으면 연다.)
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindow.show()
        return false
    }
}
