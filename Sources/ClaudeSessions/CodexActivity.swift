import Darwin
import Foundation

/// 열린 Codex CLI 세션과 그 세션이 실행 중인 명령을 찾는다 (백그라운드에서 호출).
///
/// Codex는 Claude처럼 실행 중인 세션 목록을 남기지 않는다. 대신 CLI 프로세스가 자기 기록 파일
/// (`rollout-*.jsonl`)을 열어 두므로, `codex` 프로세스가 연 파일로 세션을 알아낸다.
/// 여러 세션이 함께 쓰는 Codex 앱의 데몬(`codex app-server`)은 세션별로 나눌 수 없어 뺀다.
enum CodexActivity {
    // MARK: - 열린 세션

    /// 실행 중인 Codex CLI 세션 (키는 세션 ID). `summaries` 는 기록 파일 경로 → 요약.
    static func liveSessions(summaries: [String: SessionSummary]) -> [String: LiveSession] {
        let all = ShellActivity.allProcesses()
        var names: [Int32: String] = [:]
        for p in all { names[p.kp_proc.p_pid] = ShellActivity.processName(p) }

        var result: [String: LiveSession] = [:]
        for p in all where names[p.kp_proc.p_pid] == "codex" {
            let pid = p.kp_proc.p_pid
            let parent = p.kp_eproc.e_ppid
            // launchd 아래의 데몬과 그 데몬이 띄운 codex 프로세스는 CLI 세션이 아니다.
            guard parent > 1, names[parent] != "codex",
                  let rollout = openRollouts(of: pid).last else { continue }
            let summary = summaries[rollout]
            let stem = ((rollout as NSString).lastPathComponent as NSString).deletingPathExtension
            let sessionId = summary?.sessionId ?? String(stem.suffix(36))
            result[sessionId] = LiveSession(
                pid: pid,
                sessionId: sessionId,
                cwd: summary?.cwd ?? "",
                name: "",
                status: "",
                kind: "cli",
                startedAt: ShellActivity.startTime(p),
                host: TerminalLauncher.host(of: pid),
                source: .codex
            )
        }
        return result
    }

    /// 프로세스가 열어 둔 Codex 기록 파일 경로들.
    private static func openRollouts(of pid: Int32) -> [String] {
        let bufferSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufferSize > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bufferSize) / stride)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bufferSize)
        guard used > 0 else { return [] }

        let root = Scanner.codexSessionsDir.path + "/"
        var paths: [String] = []
        for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if path.hasPrefix(root), path.hasSuffix(".jsonl") { paths.append(path) }
        }
        return paths
    }

    // MARK: - 실행 중인 명령

    /// 결과를 기다리는 `exec` 호출.
    private struct Call {
        /// 이 호출이 새로 실행하는 명령들 (`exec_command` 의 `cmd`).
        var commands: [String]
        /// 이 호출이 출력을 확인하는 실행 세션 번호들 (`write_stdin` 의 `session_id`).
        var polled: [Int]
        var startedAt: Date?
    }

    /// 기록 파일 하나를 어디까지 읽었고, 그때까지 끝나지 않은 것이 무엇인지.
    private struct RolloutState {
        var offset: UInt64 = 0
        var callOrder: [String] = []
        var calls: [String: Call] = [:]
        /// 실행 도중 제어를 돌려주고 계속 도는 명령 (키는 실행 세션 번호).
        var sessionOrder: [Int] = []
        var sessions: [Int: RunningCommand] = [:]
        /// 턴이 진행 중인지 (`task_started` 뒤 `task_complete` 전).
        var busy = false
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [String: RolloutState] = [:]

    /// 기록 파일에서 실행 중인 명령과 턴 진행 여부를 찾는다. `since` 이전에 시작한 명령은
    /// 그 뒤 세션이 다시 시작되며 사라졌으므로 뺀다.
    static func activity(rollout url: URL, since: Date?) -> (commands: [RunningCommand], busy: Bool) {
        lock.lock()
        var state = states[url.path] ?? RolloutState()
        lock.unlock()

        advance(&state, url: url)

        lock.lock()
        states[url.path] = state
        lock.unlock()

        let cutoff = since?.addingTimeInterval(-5)
        func fresh(_ date: Date?) -> Bool {
            guard let cutoff, let date else { return true }
            return date >= cutoff
        }
        var commands: [RunningCommand] = state.sessionOrder.compactMap { state.sessions[$0] }
        for id in state.callOrder {
            guard let call = state.calls[id], !call.commands.isEmpty else { continue }
            commands.append(RunningCommand(
                id: id,
                command: call.commands.joined(separator: "\n"),
                description: "",
                startedAt: call.startedAt
            ))
        }
        return (commands.filter { fresh($0.startedAt) }, state.busy)
    }

    private static let mResponseItem = Array("\"type\":\"response_item\"".utf8)
    private static let mEvent = Array("\"type\":\"event_msg\"".utf8)

    private static func advance(_ state: inout RolloutState, url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return }
        if size < state.offset { state = RolloutState() }
        guard size > state.offset,
              (try? handle.seek(toOffset: state.offset)) != nil,
              let data = try? handle.readToEnd(),
              let lastNewline = data.lastIndex(of: 0x0A) else { return }
        let complete = data[data.startIndex...lastNewline]
        state.offset += UInt64(complete.count)

        let iso = TranscriptParser.makeISOFormatter()
        TranscriptParser.forEachLine(in: Data(complete)) { line in
            let isItem = TranscriptParser.contains(line, mResponseItem)
            guard isItem || TranscriptParser.contains(line, mEvent),
                  let obj = TranscriptParser.decode(line),
                  let payload = obj["payload"] as? [String: Any],
                  let kind = payload["type"] as? String else { return }
            let ts = (obj["timestamp"] as? String).flatMap { iso.date(from: $0) }

            switch (obj["type"] as? String, kind) {
            case ("event_msg", "task_started"):
                state.busy = true
            case ("event_msg", "task_complete"), ("event_msg", "turn_aborted"):
                state.busy = false
            case ("response_item", "custom_tool_call"):
                guard let id = payload["call_id"] as? String,
                      let input = payload["input"] as? String else { return }
                addCall(&state, id: id, call: Call(
                    commands: jsCommands(in: input), polled: jsPolledSessions(in: input), startedAt: ts
                ))
            case ("response_item", "function_call"):
                guard let id = payload["call_id"] as? String,
                      let args = (payload["arguments"] as? String).flatMap(decodeJSON) else { return }
                var commands: [String] = []
                if let cmd = args["cmd"] as? String {
                    commands = [cmd]
                } else if let argv = args["command"] as? [String] {
                    commands = [argv.joined(separator: " ")]
                }
                let polled = (args["session_id"] as? NSNumber).map { [$0.intValue] } ?? []
                addCall(&state, id: id, call: Call(commands: commands, polled: polled, startedAt: ts))
            case ("response_item", "custom_tool_call_output"), ("response_item", "function_call_output"):
                guard let id = payload["call_id"] as? String,
                      let call = state.calls.removeValue(forKey: id) else { return }
                state.callOrder.removeAll { $0 == id }
                finish(&state, call: call, chunks: outputChunks(payload["output"]))
            default:
                break
            }
        }
    }

    private static func addCall(_ state: inout RolloutState, id: String, call: Call) {
        // 셸 명령과 관계없는 호출(웹 검색 등)은 건너뛴다.
        guard !call.commands.isEmpty || !call.polled.isEmpty else { return }
        if state.calls[id] == nil { state.callOrder.append(id) }
        state.calls[id] = call
    }

    /// 호출 결과를 반영한다. 출력 조각에 `session_id` 가 있으면 그 명령은 아직 돌고 있고,
    /// 확인한 실행 세션의 조각에 `session_id` 가 없으면(대신 `exit_code`) 그 명령은 끝났다.
    private static func finish(_ state: inout RolloutState, call: Call, chunks: [[String: Any]]) {
        var stillRunning = Set<Int>()
        var nextCommand = 0
        for chunk in chunks {
            guard let sid = (chunk["session_id"] as? NSNumber)?.intValue, chunk["exit_code"] == nil else { continue }
            stillRunning.insert(sid)
            let last = (chunk["output"] as? String).flatMap(ShellActivity.lastLine(ofText:))
            if state.sessions[sid] != nil {
                if let last { state.sessions[sid]?.lastOutputLine = last }
                continue
            }
            let command = nextCommand < call.commands.count ? call.commands[nextCommand] : call.commands.last
            nextCommand += 1
            state.sessionOrder.append(sid)
            state.sessions[sid] = RunningCommand(
                id: "codex-session-\(sid)",
                command: command ?? "(실행 세션 \(sid))",
                description: "",
                startedAt: call.startedAt,
                isBackground: true,
                lastOutputLine: last
            )
        }
        for sid in call.polled where !stillRunning.contains(sid) {
            state.sessions[sid] = nil
        }
        state.sessionOrder.removeAll { state.sessions[$0] == nil }
    }

    /// 호출 결과의 출력 조각들. 결과는 텍스트 블록 배열(또는 문자열)이고, 명령 결과는 JSON 텍스트로 들어 있다.
    private static func outputChunks(_ output: Any?) -> [[String: Any]] {
        var texts: [String] = []
        if let s = output as? String {
            texts = [s]
        } else if let blocks = output as? [[String: Any]] {
            texts = blocks.compactMap { $0["text"] as? String }
        }
        return texts.compactMap { text in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{") else { return nil }
            return decodeJSON(trimmed)
        }
    }

    private static func decodeJSON(_ s: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
    }

    // MARK: - exec 입력 (자바스크립트)

    /// `tools.exec_command({cmd:`…`})` 의 `cmd` 값들. 문자열 따옴표는 `, ", ' 모두 받는다.
    private static let cmdPattern = try! NSRegularExpression(
        pattern: #"exec_command\(\s*\{[^}]*?\bcmd\s*:\s*(`(?:[^`\\]|\\.)*`|"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let pollPattern = try! NSRegularExpression(pattern: #"session_id\s*:\s*(\d+)"#)
    private static let pollListPattern = try! NSRegularExpression(
        pattern: #"\[([\d\s,]+)\]\s*\.map\(\s*\(?\s*session_id"#
    )

    private static func jsCommands(in input: String) -> [String] {
        let range = NSRange(input.startIndex..., in: input)
        return cmdPattern.matches(in: input, range: range).compactMap { m in
            guard let r = Range(m.range(at: 1), in: input) else { return nil }
            let quoted = input[r]
            return String(quoted.dropFirst().dropLast())
                .replacingOccurrences(of: "\\`", with: "`")
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\n", with: "\n")
        }
    }

    private static func jsPolledSessions(in input: String) -> [Int] {
        guard input.contains("write_stdin") else { return [] }
        let range = NSRange(input.startIndex..., in: input)
        var ids: [Int] = pollPattern.matches(in: input, range: range).compactMap { m in
            Range(m.range(at: 1), in: input).flatMap { Int(input[$0]) }
        }
        for m in pollListPattern.matches(in: input, range: range) {
            guard let r = Range(m.range(at: 1), in: input) else { continue }
            ids += input[r].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        }
        return ids
    }
}
