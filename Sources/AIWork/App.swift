import SwiftUI

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--dump") {
            dump()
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
    @State private var store = SessionStore()
    @State private var projects = ProjectStore()

    var body: some Scene {
        WindowGroup("AI Work") {
            ContentView()
                .environment(store)
                .environment(projects)
                .frame(minWidth: 900, minHeight: 480)
                .task { store.start() }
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
            SettingsView()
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

struct SettingsView: View {
    @AppStorage("terminal") private var terminal = TerminalApp.defaultApp.rawValue
    @AppStorage(Notifier.enabledKey) private var notifyOnIdle = true

    var body: some View {
        Form {
            Toggle("Claude·Codex 세션이 작업을 마치고 대기로 바뀌면 알림", isOn: $notifyOnIdle)
            Picker("이어 열 때 사용할 터미널", selection: $terminal) {
                ForEach(TerminalApp.allCases) { app in
                    Text(app.title).tag(app.rawValue)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
