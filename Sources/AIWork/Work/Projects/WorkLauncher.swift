import AppKit
import Foundation

/// 소스코드 디렉터리에서 터미널을 열고 대화형 `claude` 에 작업 지시를 넣어 시작한다.
///
/// `<프로젝트>/작업기록/<시각>/` 에 `작업지시.md` 와 `작업시작.command` 를 만들고, `.command` 를 터미널 앱으로 연다.
/// (AppleScript 를 쓰지 않으므로 자동화 권한이 필요 없다)
enum WorkLauncher {
    static let terminalKey = "terminalApp"
    static let promptFile = "작업지시.md"
    static let scriptFile = "작업시작.command"

    enum Terminal: String, CaseIterable, Identifiable {
        case tterm = "com.xiphoid.tterm"
        case terminal = "com.apple.Terminal"
        case iterm = "com.googlecode.iterm2"
        var id: String { rawValue }
        var label: String {
            switch self {
            case .tterm: return "tterm"
            case .terminal: return "터미널 (Terminal)"
            case .iterm: return "iTerm2"
            }
        }
        var isInstalled: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: rawValue) != nil }
    }

    /// 설정한 터미널 → 없으면 tterm → Terminal 순
    static var terminal: Terminal {
        if let t = UserDefaults.standard.string(forKey: terminalKey).flatMap(Terminal.init), t.isInstalled { return t }
        return Terminal.tterm.isInstalled ? .tterm : .terminal
    }

    /// 선택한 문서들로 작업 지시 기본 내용을 만든다.
    static func defaultPrompt(project: Project, docs: [DocumentItem], folder: (DocumentItem) -> URL) -> String {
        var text = docs.count == 1
            ? "아래 Dooray 문서의 내용을 이 저장소에서 작업해 줘.\n"
            : "아래 Dooray 문서 \(docs.count)개의 내용을 종합해서 이 저장소에서 작업해 줘.\n"
        text += "(프로젝트: \(project.name) · 문서 폴더: \(project.directory.path))\n"

        for (i, doc) in docs.enumerated() {
            let dir = folder(doc)
            text += "\n---\n\n## 문서 \(i + 1). \(doc.title)\n"
            text += "- 출처: \(doc.sourceLabel)\n"
            text += "- 원문: \(dir.appendingPathComponent(DocumentItem.sourceFile).path)\n"
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(DocumentItem.analysisFile).path) {
                text += "- 분석: \(dir.appendingPathComponent(DocumentItem.analysisFile).path)\n"
            }
            if doc.changedAt != nil {
                text += "- 주의: 원문이 분석 이후 변경됐습니다. 원문 파일을 기준으로 하세요.\n"
            }
            if let analysis = doc.conversation.messages.first(where: { $0.role == .assistant })?.text, !analysis.isEmpty {
                // 문서별 제목 아래로 들어가도록 분석의 제목 단계를 한 단계 낮춘다.
                let demoted = analysis.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.hasPrefix("#") ? "##" + $0 : String($0) }
                    .joined(separator: "\n")
                text += "\n### 분석 요약\n\n\(demoted)\n"
            }
        }
        text += """

        ---

        ## 진행 방식
        - 먼저 원문 파일과 관련 코드를 읽고, 무엇을 어떻게 바꿀지 계획을 보여 준 뒤 진행해.
        - 문서끼리 내용이 충돌하면 어떤 것을 따를지 물어봐.
        - 요구 사항이 불분명한 부분은 추측하지 말고 물어봐.
        """
        return text
    }

    /// 계획 세션의 계획으로 작업 지시를 만든다. 분석 요약 대신 계획 본문을 넣고, 문서는 경로만 알려 준다.
    static func planPrompt(project: Project, plan: PlanSession, planFile: URL, docs: [DocumentItem],
                           folder: (DocumentItem) -> URL) -> String {
        var text = "아래 작업 계획에 따라 이 저장소에서 작업해 줘.\n"
        text += "(프로젝트: \(project.name) · 계획 파일: \(planFile.path))\n"
        if !docs.isEmpty {
            text += "\n## 참고 문서\n"
            for doc in docs {
                let dir = folder(doc)
                text += "- \(doc.title) — \(doc.sourceLabel)\n"
                text += "  - 원문: \(dir.appendingPathComponent(DocumentItem.sourceFile).path)\n"
                if FileManager.default.fileExists(atPath: dir.appendingPathComponent(DocumentItem.analysisFile).path) {
                    text += "  - 분석: \(dir.appendingPathComponent(DocumentItem.analysisFile).path)\n"
                }
                if doc.changedAt != nil {
                    text += "  - 주의: 계획 이후 원문이 변경됐을 수 있습니다. 원문 파일을 기준으로 확인하세요.\n"
                }
            }
        }
        // 계획 본문의 제목 단계를 한 단계 낮춰 "## 계획" 아래로 넣는다.
        let body = (plan.plan ?? "").split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.hasPrefix("#") ? "#" + $0 : String($0) }
            .joined(separator: "\n")
        text += "\n---\n\n## 계획\n\n\(body)\n"
        text += """

        ---

        ## 진행 방식
        - 먼저 관련 코드를 읽고, 코드 기준으로 계획에서 고쳐야 할 점(가정이 틀린 부분 등)이 있으면 먼저 알려 줘.
        - 계획의 작업 단계 순서대로 진행하고, 단계가 끝날 때마다 확인한 내용을 짧게 알려 줘.
        - "확인이 필요한 점"에 있는 항목이나 요구 사항이 불분명한 부분은 추측하지 말고 물어봐.
        """
        return text
    }

    /// 터미널을 열어 작업을 시작한다.
    /// - sessionID: claude --session-id 로 넘길 UUID (작업 세션 추적용)
    /// - runFolder: 작업지시.md / 작업시작.command 를 저장할 폴더
    /// - addDirectory: claude 가 함께 읽을 수 있게 할 폴더 (프로젝트 폴더)
    /// - permissionMode: claude --permission-mode (자동 진행은 "auto")
    static func start(prompt: String, sessionID: String, workDirectory: URL, runFolder: URL, addDirectory: URL,
                      permissionMode: String? = nil) throws {
        try FileManager.default.createDirectory(at: runFolder, withIntermediateDirectories: true)
        let promptURL = runFolder.appendingPathComponent(promptFile)
        try prompt.write(to: promptURL, atomically: true, encoding: .utf8)

        var args = ["--session-id", quote(sessionID), "--add-dir", quote(addDirectory.path)]
            + modelArgs + completionArgs(sessionID: sessionID)
        if let permissionMode { args += ["--permission-mode", quote(permissionMode)] }
        // --add-dir 은 값을 여러 개 받으므로 '--' 로 옵션을 끝내고 작업 지시를 넘긴다.
        args += ["--", "\"$(cat \(quote(promptURL.path)))\""]
        // tterm 이고 "작업 중 숨기기"가 켜져 있으면 창 없이 시작한다 (입력이 필요할 때 앱이 띄움)
        try launch(args: args, workDirectory: workDirectory,
                   script: runFolder.appendingPathComponent(scriptFile),
                   banner: "▶ 작업 지시: \(promptURL.path)",
                   hidden: ClaudeSessionMonitor.hideWhileBusy)
    }

    /// 끝난 세션을 이어서 연다 (claude --resume).
    /// - promptFile: 주면 그 내용을 첫 메시지로 보낸다 (리뷰 지적 사항·계획 변경 전달용, tterm 이면 창 없이 연다)
    static func resume(sessionID: String, workDirectory: URL, runFolder: URL, addDirectory: URL,
                       promptFile: URL? = nil) throws {
        var args = ["--resume", quote(sessionID), "--add-dir", quote(addDirectory.path)]
            + modelArgs + completionArgs(sessionID: sessionID)
        if promptFile != nil { args += ["--permission-mode", "auto"] }
        if let promptFile { args += ["--", "\"$(cat \(quote(promptFile.path)))\""] }
        try launch(args: args, workDirectory: workDirectory,
                   script: runFolder.appendingPathComponent(promptFile == nil ? "이어서열기.command" : "이어서지시.command"),
                   banner: promptFile.map { "▶ 이어서 지시: \($0.path)" } ?? "▶ 세션 이어서 열기: \(sessionID)",
                   hidden: promptFile != nil && ClaudeSessionMonitor.hideWhileBusy)
    }

    /// 작업을 모두 끝냈을 때 앱에 완료 신호를 보내라는 지시 + 그 curl 명령만 권한 확인 없이 허용
    private static func completionArgs(sessionID: String) -> [String] {
        let url = "http://127.0.0.1:\(CompletionServer.port)/done/\(sessionID)"
        let command = "curl -s -m 2 -X POST \(url)"
        let instruction = """
        이 세션은 AI Work 앱이 띄우고 관리한다.
        사용자가 요청한 작업을 모두 끝냈을 때에만, 최종 답변을 쓰기 직전에 Bash 로 다음 명령을 한 번 실행해 AI Work 에 완료를 알려라.
        \(command) --data-binary '<한 줄 요약>' || true
        - <한 줄 요약> 자리에는 한 일을 한국어 한 줄로 쓴다. 작은따옴표는 쓰지 않는다.
        - 사용자에게 질문하거나 확인·승인을 기다리며 멈출 때, 일부만 끝냈을 때는 실행하지 않는다.
        - 명령이 실패해도 무시하고 계속한다.
        - git commit / git push 는 하지 않는다. 커밋과 푸시는 리뷰가 끝난 뒤 사용자가 결정한다.
        """
        return ["--append-system-prompt", quote(instruction),
                "--allowedTools", quote("Bash(\(command):*)")]
    }

    private static var modelArgs: [String] {
        let work = UserDefaults.standard.string(forKey: AIStage.workModelKey).flatMap { $0.isEmpty ? nil : $0 }
        guard let model = work ?? UserDefaults.standard.string(forKey: ClaudeCLI.modelKey), !model.isEmpty else { return [] }
        return ["--model", quote(model)]
    }

    private static func launch(args: [String], workDirectory: URL, script scriptURL: URL, banner: String,
                               hidden: Bool = false) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: workDirectory.path) else {
            throw StoreError.message("작업 디렉터리가 없습니다: \(workDirectory.path)")
        }
        try fm.createDirectory(at: scriptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let claude = UserDefaults.standard.string(forKey: ClaudeCLI.pathKey).flatMap { $0.isEmpty ? nil : $0 } ?? "claude"
        let script = """
        #!/bin/zsh -l
        # AI Work 가 만든 실행 스크립트
        cd \(quote(workDirectory.path)) || { echo "작업 디렉터리로 이동하지 못했습니다."; exit 1; }
        clear
        echo "▶ 작업 디렉터리: $PWD"
        echo \(quote(banner))
        echo
        # 이 터미널에서 실행되는 claude 가 API 키 과금으로 바뀌지 않도록
        unset ANTHROPIC_API_KEY
        exec \(quote(claude)) \(args.joined(separator: " "))
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        // tterm 제어 소켓으로 창 없이 연다. tterm 이 꺼져 있거나 open 명령을 모르면 아래처럼 창으로 연다.
        if hidden, terminal == .tterm, TtermControl.open(path: scriptURL.path, detached: true) { return }

        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: terminal.rawValue) else {
            throw StoreError.message("터미널 앱을 찾지 못했습니다.")
        }
        NSWorkspace.shared.open([scriptURL], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    private static let runsDirectory = "작업기록"

    /// 작업기록 폴더에 남은 실행 스크립트에서 읽은, 이 프로젝트가 시작한 작업 세션 ID
    static func startedSessionIDs(in project: Project) -> Set<String> {
        let runs = project.directory.appendingPathComponent(runsDirectory, isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(at: runs, includingPropertiesForKeys: nil)) ?? []
        return Set(folders.compactMap { folder in
            guard let text = try? String(contentsOf: folder.appendingPathComponent(scriptFile), encoding: .utf8),
                  let match = text.firstMatch(of: #/--session-id '?([0-9a-fA-F-]{36})/#) else { return nil }
            return String(match.1)
        })
    }

    /// <프로젝트>/작업기록/2026-12-03_1530
    static func newRunFolder(in project: Project) -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        return project.directory
            .appendingPathComponent(runsDirectory, isDirectory: true)
            .appendingPathComponent(f.string(from: Date()), isDirectory: true)
    }

    /// 폴더에서 claude 를 열어 Claude Code 의 "이 폴더를 신뢰할까요?" 확인을 받게 한다. (신뢰해야 MCP 서버를 띄운다)
    static func trust(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("AI Work 폴더 신뢰.command")
        try launch(args: [], workDirectory: directory, script: script,
                   banner: "신뢰 확인에서 Yes 를 고른 뒤 /exit 로 닫으세요. 이 폴더 아래 모든 프로젝트에 적용됩니다.")
    }

    /// 작업 디렉터리에서 터미널만 연다.
    static func openTerminal(at directory: URL) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: terminal.rawValue) else { return }
        NSWorkspace.shared.open([directory], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    /// 현재 git 브랜치 (.git/HEAD 를 직접 읽음)
    static func gitBranch(of directory: URL) -> String? {
        Git.branchFromHEAD(directory)
    }

    /// zsh 작은따옴표 인용
    static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
