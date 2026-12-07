import AppKit
import Foundation

enum TerminalApp: String, CaseIterable, Identifiable {
    case tterm
    case terminal
    case alacritty

    static let defaultApp = TerminalApp.tterm

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tterm: return "tterm"
        case .terminal: return "터미널 (Terminal.app)"
        case .alacritty: return "Alacritty"
        }
    }
}

enum TerminalLauncher {
    struct LaunchError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 세션을 tterm에서 창 없이(detach) 이어 연다. 보려면 tterm에서 다시 붙이거나 "터미널로 이동"을 누른다.
    static func resumeDetached(_ session: SessionSummary) throws {
        let (cwd, command) = try resumeTarget(session)
        try checkDirectory(cwd)
        let script = try writeScript(command, at: cwd, name: resumeScriptName(session))
        guard TtermControl.open(path: script.path, detached: true) else {
            throw LaunchError(message: "tterm에 detach로 열기를 요청하지 못했습니다. tterm이 실행 중인지 확인하세요.")
        }
    }

    /// 세션의 작업 폴더에서 `claude --resume <id>` (Codex는 `codex resume <id>`) 를 새 터미널 창으로 실행한다.
    static func resume(_ session: SessionSummary, in app: TerminalApp) throws {
        let (cwd, command) = try resumeTarget(session)
        try launch(command, at: cwd, in: app, scriptName: resumeScriptName(session))
    }

    /// 폴더에서 새 세션(`claude` / `codex`)을 새 터미널 창으로 시작한다.
    static func startNewSession(_ source: SessionSource, at cwd: String, in app: TerminalApp) throws {
        try launch(source.newInvocation, at: cwd, in: app, scriptName: "new-\(UUID().uuidString)")
    }

    private static func resumeTarget(_ session: SessionSummary) throws -> (cwd: String, command: String) {
        guard let cwd = session.cwd else {
            throw LaunchError(message: "이 세션의 작업 폴더를 알 수 없습니다.")
        }
        return (cwd, session.source.resumeInvocation(sessionId: session.sessionId))
    }

    private static func resumeScriptName(_ session: SessionSummary) -> String {
        "resume-\(projectKey(forPath: session.sessionId))"
    }

    private static func checkDirectory(_ cwd: String) throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            throw LaunchError(message: "작업 폴더가 더 이상 존재하지 않습니다.\n\(cwd)")
        }
    }

    private static func writeScript(_ command: String, at cwd: String, name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AIWork", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("\(name).command")
        // 로그인+대화형 셸로 실행해 사용자의 PATH 설정(.zshrc 등)이 적용되게 한다.
        let body = "#!/bin/zsh\ncd \(shellQuote(cwd)) || exit 1\nexec /bin/zsh -ilc \(shellQuote(command))\n"
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    private static func launch(_ command: String, at cwd: String, in app: TerminalApp, scriptName: String) throws {
        try checkDirectory(cwd)

        switch app {
        case .tterm, .terminal:
            // 두 앱 모두 `.command` 스크립트를 열면 새 창에서 실행한다.
            let script = try writeScript(command, at: cwd, name: scriptName)
            try run("/usr/bin/open", ["-a", app == .tterm ? "tterm" : "Terminal", script.path])

        case .alacritty:
            try run("/usr/bin/open", [
                "-na", "Alacritty", "--args",
                "--working-directory", cwd,
                "-e", "/bin/zsh", "-ilc", command,
            ])
        }
    }

    /// 실행 중인 세션을 띄운 터미널 앱을 앞으로 가져온다.
    /// tterm이면 세션의 tty에 포커스 요청 시퀀스를 써서 해당 창·탭까지 선택하게 한다.
    static func focusTerminal(of pid: Int32) throws {
        guard let app = hostApp(of: pid) else {
            if let host = host(of: pid) {
                throw LaunchError(message: """
                    이 세션은 터미널 창이 아니라 \(host.name)(PID \(host.pid)) 안에서 실행 중이라 앞으로 가져올 창이 없습니다.
                    \(host.name)에서 세션에 다시 붙거나, 필요 없으면 세션 프로세스(PID \(pid))를 종료하세요.
                    """)
            }
            throw LaunchError(message: "이 세션을 띄운 터미널 앱을 찾지 못했습니다. (PID \(pid))")
        }
        if app.bundleIdentifier == ttermBundleID {
            requestTtermFocus(sessionPID: pid)
        }
        app.activate(options: [])
    }

    static let ttermBundleID = "com.xiphoid.tterm"

    /// 세션이 tterm에서 돌고 있으면 그 tty 경로(`/dev/ttys012`), 아니면 nil.
    static func ttermTTY(of pid: Int32) -> String? {
        guard hostApp(of: pid)?.bundleIdentifier == ttermBundleID else { return nil }
        return ttyPath(of: pid)
    }

    /// 세션 프로세스의 부모를 거슬러 올라가 Dock에 보이는 첫 앱(세션을 띄운 터미널 앱)을 찾는다.
    private static func hostApp(of pid: Int32) -> NSRunningApplication? {
        var current = pid
        for _ in 0..<32 {
            guard let parent = processInfo(of: current)?.kp_eproc.e_ppid, parent > 1 else { return nil }
            if let app = NSRunningApplication(processIdentifier: parent), app.activationPolicy == .regular {
                return app
            }
            current = parent
        }
        return nil
    }

    /// 세션을 띄운 프로그램. Dock에 보이는 앱을 찾으면 그 앱을, 못 찾으면 셸이 아닌 가장 가까운 조상
    /// 프로세스(tmux 서버, Herdr 데몬 등)를 "분리된" 호스트로 돌려준다. 셸뿐이면 nil.
    static func host(of pid: Int32) -> SessionHost? {
        var current = pid
        var nearestNonShell: (pid: Int32, path: String)?
        for _ in 0..<32 {
            guard let parent = processInfo(of: current)?.kp_eproc.e_ppid, parent > 1 else { break }
            if let app = NSRunningApplication(processIdentifier: parent), app.activationPolicy == .regular {
                let bundlePath = app.bundleURL?.path
                let name = app.localizedName
                    ?? bundlePath.map { FileManager.default.displayName(atPath: $0) }
                    ?? "PID \(parent)"
                return SessionHost(pid: parent, name: name, bundlePath: bundlePath, isDetached: false)
            }
            if nearestNonShell == nil, let path = executablePath(of: parent),
               !shellNames.contains((path as NSString).lastPathComponent) {
                nearestNonShell = (parent, path)
            }
            current = parent
        }
        guard let (hostPID, path) = nearestNonShell else { return nil }
        let bundlePath = enclosingAppBundle(of: path)
        let name = bundlePath.map { bundle -> String in
            let display = FileManager.default.displayName(atPath: bundle)
            return display.hasSuffix(".app") ? String(display.dropLast(4)) : display
        } ?? (path as NSString).lastPathComponent
        return SessionHost(pid: hostPID, name: name, bundlePath: bundlePath, isDetached: true)
    }

    private static let shellNames: Set<String> = [
        "zsh", "-zsh", "bash", "-bash", "sh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "xonsh", "login",
    ]

    private static func executablePath(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// 실행 파일을 담고 있는 가장 바깥쪽 `.app` 번들 경로.
    private static func enclosingAppBundle(of path: String) -> String? {
        let parts = (path as NSString).pathComponents
        guard let index = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return NSString.path(withComponents: Array(parts[...index]))
    }

    private static func ttyPath(of pid: Int32) -> String? {
        guard let dev = processInfo(of: pid)?.kp_eproc.e_tdev, dev != -1,
              let name = devname(dev, S_IFCHR) else { return nil }
        return "/dev/" + String(cString: name)
    }

    /// tterm 전용 제어 시퀀스 `ESC _ T focus ESC \` 를 세션의 tty에 쓴다.
    /// tterm은 이 출력을 받은 터미널의 창과 탭을 앞으로 가져온다 (화면에는 아무것도 찍히지 않는다).
    private static func requestTtermFocus(sessionPID pid: Int32) {
        guard let tty = ttyPath(of: pid) else { return }
        let fd = open(tty, O_WRONLY | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let sequence: [UInt8] = [0x1B, 0x5F] + Array("Tfocus".utf8) + [0x1B, 0x5C]
        _ = sequence.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    private static func processInfo(of pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info
    }

    private static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let err = Pipe()
        p.standardError = err
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw LaunchError(message: "터미널을 열지 못했습니다.\n\(msg)")
        }
    }

    static func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func revealInFinder(_ path: String) {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }
}
