import AppKit
import Darwin
import Foundation

/// 실행 중인 Claude Code 세션 감시.
///
/// Claude Code 는 실행 중인 세션마다 `~/.claude/sessions/<pid>.json` 을 남긴다
/// (`sessionId`, `status`: busy/idle/shell, `cwd`, `startedAt` …). 대화 기록은
/// `~/.claude/projects/<인코딩된 cwd>/<sessionId>.jsonl`. 둘 다 읽기만 한다.
/// (참고: AI Sessions 의 SessionStore / TerminalLauncher)
@MainActor
final class ClaudeSessionMonitor: ObservableObject {
    struct Live: Equatable {
        let pid: Int32
        let status: String
        /// status 가 waiting 일 때 이유 (예: "input needed")
        var waitingFor: String? = nil

        var label: String {
            switch status {
            case "busy": return "작업 중"
            case "idle": return "대기"
            case "waiting": return "입력 대기"
            case "shell": return "셸 실행 중"
            default: return status.isEmpty ? "실행 중" : status
            }
        }
    }

    struct Activity: Equatable {
        var lastText: String?
        var lastActivity: Date?
    }

    /// sessionId → 실행 정보 (실행 중인 것만)
    @Published private(set) var live: [String: Live] = [:]
    /// sessionId → 마지막 응답/활동 (관심 있는 세션만)
    @Published private(set) var activity: [String: Activity] = [:]

    /// 기록을 읽을 세션 ID (MyDog 에서 띄운 세션)
    var watched: Set<String> = [] {
        didSet { if watched != oldValue { refresh() } }
    }

    private var timer: Timer?
    /// 완료 신호를 받아, 대기 상태가 되면 종료할 세션
    private var pendingClose: Set<String> = []
    private static let claudeDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")

    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        let watched = self.watched
        Task.detached(priority: .utility) {
            let live = Self.readLiveSessions()
            var activity: [String: Activity] = [:]
            for id in watched { activity[id] = Self.readActivity(sessionID: id) }
            await MainActor.run {
                if self.live != live { self.live = live }
                if self.activity != activity { self.activity = activity }
                self.closePending()
                self.updateVisibility()
            }
        }
    }

    // MARK: - 종료

    // MARK: - 작업 중 터미널 숨기기 (tterm)

    nonisolated static let hideWhileBusyKey = "hideTerminalWhileBusy"
    /// 기본: 켬
    nonisolated static var hideWhileBusy: Bool { UserDefaults.standard.object(forKey: hideWhileBusyKey) as? Bool ?? true }

    /// 숨기기를 적용할 세션 (MyDog 이 띄운 작업 세션 전체)
    var managed: Set<String> = []
    /// 완료 신호를 받은 세션 (입력 대기로 보지 않음)
    var completed: Set<String> = []
    /// 입력이 필요해 터미널을 띄웠을 때
    var onNeedsInput: (String, String?) -> Void = { _, _ in }
    private var lastStatus: [String: String] = [:]
    /// 숨긴 세션 (작업 중)
    @Published private(set) var hidden: Set<String> = []
    /// 터미널에서 사용자의 답을 기다리는 작업 세션: 입력 대기(waiting)이거나, 완료 신호 없이 턴을 끝냄(busy → idle)
    @Published private(set) var awaitingReply: Set<String> = []

    /// busy 가 되면 tterm 창에서 떼어 내고, 다음 경우 다시 띄운다.
    /// - waiting: claude 가 사용자 입력(질문 답·권한 확인)을 기다림
    /// - busy → idle 인데 완료 신호가 없음 (질문하고 턴을 끝냄)
    private func updateVisibility() {
        let enabled = Self.hideWhileBusy
        for (id, l) in live where managed.contains(id) {
            let prev = lastStatus[id]
            lastStatus[id] = l.status
            // 숨기기 설정과 상관없이 "답을 기다림" 상태는 따로 기억한다
            if l.status == "waiting"
                || (l.status == "idle" && prev == "busy" && !completed.contains(id) && !pendingClose.contains(id)) {
                if !awaitingReply.contains(id) { awaitingReply.insert(id) }
            } else if l.status == "busy" || completed.contains(id) || pendingClose.contains(id) {
                if awaitingReply.contains(id) { awaitingReply.remove(id) }
            }
            guard enabled, prev != l.status else { continue }
            if l.status == "busy" {
                if let tty = ttyIfTterm(l.pid), TtermControl.detach(tty: tty) { hidden.insert(id) }
            } else if l.status == "waiting" {
                // 숨긴 적이 없어도(앱 재시작 등) 앞으로 가져온다
                if let tty = ttyIfTterm(l.pid) { TtermControl.focus(tty: tty) }
                hidden.remove(id)
                onNeedsInput(id, l.waitingFor)
            } else if l.status == "idle", prev == "busy", !completed.contains(id), !pendingClose.contains(id) {
                if hidden.contains(id), let tty = ttyIfTterm(l.pid) { TtermControl.focus(tty: tty) }
                hidden.remove(id)
                onNeedsInput(id, nil)
            }
        }
        for id in lastStatus.keys where live[id] == nil {
            lastStatus[id] = nil
            hidden.remove(id)
            awaitingReply.remove(id)
        }
    }

    /// 사용자가 직접 터미널을 띄웠을 때 (다음에 busy 로 바뀌면 다시 숨김)
    func markShown(_ sessionID: String) { hidden.remove(sessionID) }

    /// 숨긴 터미널을 다시 보이게 한다.
    func show(_ sessionID: String) {
        guard let l = live[sessionID] else { return }
        if let tty = ttyIfTterm(l.pid) { TtermControl.focus(tty: tty) }
        hidden.remove(sessionID)
    }

    private func ttyIfTterm(_ pid: Int32) -> String? {
        guard Self.hostApp(of: pid)?.bundleIdentifier == WorkLauncher.Terminal.tterm.rawValue else { return nil }
        return Self.ttyPath(of: pid)
    }

    /// claude 프로세스에 SIGTERM 을 보낸다. 작업 세션은 `exec claude` 로 띄우므로 터미널 탭의 프로세스도 끝난다.
    /// (대화 기록은 남으므로 나중에 --resume 으로 이어서 열 수 있다)
    func terminate(_ sessionID: String) {
        pendingClose.remove(sessionID)
        guard let pid = live[sessionID]?.pid else { return }
        kill(pid, SIGTERM)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.refresh() }
    }

    /// 완료 신호 직후에는 claude 가 아직 최종 답변을 쓰는 중이므로, 대기(idle) 상태가 되면 종료한다.
    func closeWhenIdle(_ sessionID: String) {
        pendingClose.insert(sessionID)
        refresh()
    }

    func cancelClose(_ sessionID: String) { pendingClose.remove(sessionID) }

    /// 완료 신호 뒤 대기 상태에서 종료했을 때 (리뷰 시작용)
    var onClosedAfterDone: (String) -> Void = { _ in }

    func isClosePending(_ sessionID: String) -> Bool { pendingClose.contains(sessionID) }

    private func closePending() {
        for id in pendingClose {
            switch live[id]?.status {
            case nil: pendingClose.remove(id)          // 이미 종료됨
            case "idle":
                terminate(id)
                onClosedAfterDone(id)
            default: break                             // 아직 작업 중
            }
        }
    }

    // MARK: - 읽기

    /// 지금 실행 중인 claude 세션인지 (~/.claude/sessions 를 바로 읽음)
    nonisolated static func isLive(_ sessionID: String) -> Bool { readLiveSessions()[sessionID] != nil }

    nonisolated private static func readLiveSessions() -> [String: Live] {
        let dir = claudeDir.appendingPathComponent("sessions")
        var result: [String: Live] = [:]
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let pid = (obj["pid"] as? NSNumber)?.int32Value,
                  let sid = obj["sessionId"] as? String,
                  isAlive(pid) else { continue }
            result[sid] = Live(pid: pid, status: obj["status"] as? String ?? "",
                               waitingFor: obj["waitingFor"] as? String)
        }
        return result
    }

    nonisolated private static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// 기록 파일 끝부분에서 마지막 assistant 텍스트를 찾는다.
    nonisolated private static func readActivity(sessionID: String) -> Activity {
        guard let url = transcriptURL(sessionID: sessionID) else { return Activity() }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let handle = try? FileHandle(forReadingFrom: url) else { return Activity(lastActivity: modified) }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let chunk: UInt64 = 256 * 1024
        try? handle.seek(toOffset: size > chunk ? size - chunk : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")

        for line in lines.reversed() {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  obj["type"] as? String == "assistant",
                  let message = obj["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { continue }
            let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let oneLine = text.replacingOccurrences(of: "\n", with: " ")
                return Activity(lastText: String(oneLine.prefix(200)), lastActivity: modified)
            }
        }
        return Activity(lastActivity: modified)
    }

    nonisolated static func transcriptURL(sessionID: String) -> URL? {
        let projects = claudeDir.appendingPathComponent("projects")
        let dirs = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs {
            let file = dir.appendingPathComponent("\(sessionID).jsonl")
            if FileManager.default.fileExists(atPath: file.path) { return file }
        }
        return nil
    }

    // MARK: - 터미널로 이동

    /// 세션을 띄운 터미널 앱을 앞으로 가져온다. tterm 이면 그 창·탭까지 선택한다.
    static func focusTerminal(pid: Int32) throws {
        guard let app = hostApp(of: pid) else {
            throw StoreError.message("이 세션을 띄운 터미널 창을 찾지 못했습니다. (PID \(pid))")
        }
        if app.bundleIdentifier == WorkLauncher.Terminal.tterm.rawValue, let tty = ttyPath(of: pid),
           TtermControl.focus(tty: tty) {
            // 제어 소켓으로 처리됨 (떼어 낸 터미널이면 새 창으로 열림)
        } else if app.bundleIdentifier == WorkLauncher.Terminal.tterm.rawValue, let tty = ttyPath(of: pid) {
            // tterm 전용 제어 시퀀스 ESC _ Tfocus ESC \ — 받은 터미널의 창·탭을 앞으로 가져온다.
            let fd = open(tty, O_WRONLY | O_NOCTTY | O_NONBLOCK)
            if fd >= 0 {
                let seq: [UInt8] = [0x1B, 0x5F] + Array("Tfocus".utf8) + [0x1B, 0x5C]
                _ = seq.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                close(fd)
            }
        }
        app.activate(options: [])
    }

    /// 부모 프로세스를 거슬러 올라가 Dock 에 보이는 첫 앱(터미널)을 찾는다.
    static func hostApp(of pid: Int32) -> NSRunningApplication? {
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

    static func ttyPath(of pid: Int32) -> String? {
        guard let dev = processInfo(of: pid)?.kp_eproc.e_tdev, dev != -1,
              let name = devname(dev, S_IFCHR) else { return nil }
        return "/dev/" + String(cString: name)
    }

    private static func processInfo(of pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info
    }
}
