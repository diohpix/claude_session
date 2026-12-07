import Foundation

/// 세션을 만든 도구.
enum SessionSource: String, Hashable, CaseIterable {
    case claude
    case codex

    var title: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        }
    }

    /// 새 세션을 시작하는 명령 (작업 폴더에서 실행).
    var newInvocation: String { rawValue }

    /// 세션을 다시 여는 명령 (작업 폴더에서 실행).
    func resumeInvocation(sessionId: String) -> String {
        switch self {
        case .claude: return "claude --resume \(shellArg(sessionId))"
        case .codex: return "codex resume \(shellArg(sessionId))"
        }
    }
}

/// `~/.claude/sessions/<pid>.json` 에 기록된, 지금 실행 중인 세션.
struct LiveSession: Hashable {
    let pid: Int32
    let sessionId: String
    let cwd: String
    let name: String
    var status: String
    let kind: String
    let startedAt: Date?
    /// 세션을 띄운 프로그램. 부모 프로세스를 따라 올라가 찾는다.
    var host: SessionHost?
    /// Bash로 실행했지만 아직 끝나지 않은 명령 (기록 파일에서 찾는다).
    var commands: [RunningCommand] = []
    /// 그 명령 아래에서 실제로 돌고 있는 프로그램.
    var processes: [ShellProcess] = []
    var source: SessionSource = .claude
    /// 명령을 자식으로 띄우는 프로세스가 `pid` 와 다를 때 그 PID (대화형 Codex는 공용 데몬).
    var commandRootPID: Int32?

    /// 세션이 GUI 터미널 창에 붙어 있지 않다 (tmux·Herdr 같은 데몬 안에서 돌거나 창이 닫힌 뒤 남은 프로세스).
    var isDetached: Bool { host?.isDetached ?? true }

    /// 사용자의 답을 기다리는 중 (권한 확인, 질문 등).
    var needsInput: Bool { status == "waiting" }

    var statusLabel: String {
        switch status {
        case "busy": return "작업 중"
        case "idle": return "대기"
        case "shell": return "셸 실행 중"
        case "waiting": return "입력 대기"
        case "": return "열림"
        default: return status
        }
    }
}

/// 열린 세션을 띄운 프로그램.
struct SessionHost: Hashable {
    /// 호스트 프로세스의 PID.
    let pid: Int32
    /// 화면에 보일 이름 ("tterm", "Herdr Core", "tmux" …).
    let name: String
    /// 앱 번들 경로. 아이콘을 가져오는 데 쓴다. 번들 밖의 실행 파일이면 nil.
    let bundlePath: String?
    /// GUI 터미널 앱(Dock에 보이는 앱)이 아니라 백그라운드 프로세스인지.
    let isDetached: Bool
}

/// 세션 기록 파일(jsonl) 하나의 요약.
struct SessionSummary: Identifiable, Hashable {
    /// 기록 파일 경로. 아직 기록 파일이 없는 열린 세션은 `live:<sessionId>`.
    let id: String
    var source: SessionSource = .claude
    var sessionId: String
    let fileURL: URL?
    /// 프로젝트 그룹 키. Claude는 `~/.claude/projects` 아래의 폴더 이름,
    /// Codex는 작업 폴더를 같은 규칙으로 바꾼 값이라 같은 폴더의 세션이 한 그룹으로 묶인다.
    var projectDir: String
    var cwd: String?
    var title: String?
    var firstPrompt: String?
    var gitBranch: String?
    var startedAt: Date?
    var modifiedAt: Date
    var size: Int64

    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        if let firstPrompt, !firstPrompt.isEmpty { return firstPrompt }
        return "(제목 없음)"
    }

    var projectPath: String { cwd ?? projectDir }

    var projectName: String {
        guard let cwd else { return projectDir }
        return (cwd as NSString).lastPathComponent
    }

    var resumeCommand: String? {
        guard let cwd else { return nil }
        return "cd \(shellQuote(cwd)) && \(source.resumeInvocation(sessionId: sessionId))"
    }
}

struct ProjectGroup: Identifiable, Hashable {
    let id: String
    let name: String
    let path: String
    let count: Int
    let latest: Date
}

struct TranscriptMessage: Identifiable, Hashable {
    enum Role { case user, assistant }
    let id: Int
    let role: Role
    var text: String
    var tools: [String]
    let timestamp: Date?
}

enum SidebarItem: Hashable {
    /// 지금 열려 있는 세션
    case live
    /// 답을 기다리는 세션
    case waiting
    case all
    /// 사용자가 만든 프로젝트
    case project(Project.ID)
    /// 어느 프로젝트에도 속하지 않은 작업 폴더 (키는 `SessionSummary.projectDir`)
    case folder(String)
}

func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// 세션 ID처럼 보통은 안전한 값. 뜻밖의 문자가 있을 때만 따옴표로 감싼다.
func shellArg(_ s: String) -> String {
    let safe = !s.isEmpty && s.utf8.allSatisfy { c in
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x2D || c == 0x5F
    }
    return safe ? s : shellQuote(s)
}

/// 작업 폴더 경로를 Claude의 프로젝트 폴더 이름 규칙(영숫자가 아닌 글자는 `-`)으로 바꾼다.
func projectKey(forPath path: String) -> String {
    String(String.UnicodeScalarView(path.utf16.map { u -> Unicode.Scalar in
        let alnum = (u >= 0x30 && u <= 0x39) || (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A)
        return alnum ? Unicode.Scalar(UInt8(u)) : "-"
    }))
}

func abbreviateHome(_ path: String) -> String {
    let home = NSHomeDirectory()
    if path == home { return "~" }
    if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
    return path
}
