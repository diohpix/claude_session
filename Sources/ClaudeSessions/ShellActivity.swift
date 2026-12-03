import Darwin
import Foundation

/// Claude(Bash 도구)나 Codex(`exec_command`)가 실행했지만 아직 끝나지 않은 명령.
struct RunningCommand: Hashable, Identifiable {
    /// Claude는 `tool_use` 블록의 id, Codex는 호출의 `call_id` 나 실행 세션 번호.
    let id: String
    let command: String
    /// Claude가 붙인 한 줄 설명. 없으면 빈 문자열.
    let description: String
    let startedAt: Date?
    /// 결과를 기다리지 않고 뒤에서 계속 도는 명령. Claude는 `run_in_background` 나 시간 초과로
    /// 넘어간 명령, Codex는 실행 도중 제어를 돌려준(`session_id`) 명령.
    var isBackground = false
    /// Claude 백그라운드 명령의 출력 파일.
    var outputPath: String?
    /// 백그라운드 명령 출력의 마지막 줄.
    var lastOutputLine: String?

    var displayText: String {
        description.isEmpty ? TranscriptParser.oneLine(command, limit: 120) : description
    }
}

/// 세션 프로세스 아래에서 실제로 돌고 있는 프로그램.
struct ShellProcess: Hashable, Identifiable {
    let pid: Int32
    let name: String
    let startedAt: Date?

    var id: Int32 { pid }
}

/// 열린 세션이 지금 셸에서 하고 있는 일을 찾는다 (백그라운드에서 호출).
enum ShellActivity {
    private static let mToolUse = Array("\"tool_use\"".utf8)
    private static let mToolResult = Array("\"tool_result\"".utf8)
    private static let mNotification = Array("<task-notification>".utf8)
    private static let mNotifiedToolUse = Array("<tool-use-id>".utf8)

    // MARK: - 기록 파일

    /// 기록 파일 하나를 어디까지 읽었고, 그때까지 끝나지 않은 명령이 무엇인지.
    /// 기록 파일은 뒤에 덧붙기만 하므로 다음에는 늘어난 부분만 읽는다.
    private struct TranscriptState {
        var offset: UInt64 = 0
        var order: [String] = []
        var pending: [String: RunningCommand] = [:]
        /// 백그라운드 작업 ID → 그 작업을 시작한 Bash 호출의 id.
        var taskToolUse: [String: String] = [:]
        /// 결과를 기다리는 작업 중지 호출(`TaskStop`, `KillShell`)의 id → 중지할 작업 ID.
        var stopCalls: [String: String] = [:]
    }

    /// 백그라운드 작업을 중지하는 도구와 작업 ID를 담는 입력 키.
    private static let stopTools: [String: String] = ["TaskStop": "task_id", "KillShell": "shell_id"]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var states: [String: TranscriptState] = [:]

    /// 기록 파일에서 아직 끝나지 않은 Bash 호출을 찾는다. 포그라운드 명령은 결과가 기록되면,
    /// 백그라운드 명령은 완료 알림(`<task-notification>`)이 기록되면 끝난 것으로 본다.
    /// `since` 이전에 시작한 명령은 그 뒤 세션이 다시 시작되며 사라졌으므로 뺀다.
    static func runningCommands(transcript url: URL, since: Date?) -> [RunningCommand] {
        lock.lock()
        var state = states[url.path] ?? TranscriptState()
        lock.unlock()

        advance(&state, url: url)

        lock.lock()
        states[url.path] = state
        lock.unlock()

        let cutoff = since?.addingTimeInterval(-5)
        return state.order.compactMap { id -> RunningCommand? in
            guard var cmd = state.pending[id] else { return nil }
            if let cutoff, let started = cmd.startedAt, started < cutoff { return nil }
            if let path = cmd.outputPath {
                cmd.lastOutputLine = lastLine(ofFile: path)
                // 중지된 작업은 출력 끝에 이 표시가 남는다. 기록 파일에 중지가 남지 않는 경로를 대비한다.
                if cmd.lastOutputLine == "[killed]" { return nil }
            }
            return cmd
        }
    }

    /// 지난번에 읽은 곳부터 파일 끝까지(마지막 완성된 줄까지) 읽어 상태를 갱신한다.
    private static func advance(_ state: inout TranscriptState, url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return }
        // 파일이 줄었다면(다시 쓰였다면) 처음부터 읽는다.
        if size < state.offset { state = TranscriptState() }
        guard size > state.offset,
              (try? handle.seek(toOffset: state.offset)) != nil,
              let data = try? handle.readToEnd(),
              let lastNewline = data.lastIndex(of: 0x0A) else { return }
        // 아직 쓰는 중인 마지막 줄은 다음에 읽는다.
        let complete = data[data.startIndex...lastNewline]
        state.offset += UInt64(complete.count)

        let iso = TranscriptParser.makeISOFormatter()
        TranscriptParser.forEachLine(in: Data(complete)) { line in
            let hasUse = TranscriptParser.contains(line, mToolUse)
            let hasResult = TranscriptParser.contains(line, mToolResult)
            // 완료 알림은 대기열·첨부 줄로 들어온다. 도구 호출이나 결과 안에 같은 글자가 들어 있는
            // 줄(명령 출력 등)은 알림이 아니므로 건너뛴다.
            if !hasUse, !hasResult, TranscriptParser.contains(line, mNotification) {
                for id in notifiedToolUseIDs(in: line) { state.pending[id] = nil }
                return
            }
            guard hasUse || hasResult,
                  let obj = TranscriptParser.decode(line),
                  obj["isSidechain"] as? Bool != true,
                  // `api-request-blob` 같은 줄에도 지난 호출의 사본이 들어 있으므로 실제 대화 줄만 본다.
                  let type = obj["type"] as? String, type == "assistant" || type == "user",
                  let msg = obj["message"] as? [String: Any],
                  let blocks = msg["content"] as? [[String: Any]] else { return }
            let ts = (obj["timestamp"] as? String).flatMap { iso.date(from: $0) }
            let background = obj["toolUseResult"] as? [String: Any]
            for b in blocks {
                switch b["type"] as? String {
                case "tool_use":
                    if type == "assistant", let name = b["name"] as? String, let key = stopTools[name],
                       let id = b["id"] as? String,
                       let taskID = (b["input"] as? [String: Any])?[key] as? String {
                        state.stopCalls[id] = taskID
                        continue
                    }
                    guard type == "assistant",
                          b["name"] as? String == "Bash",
                          let id = b["id"] as? String, state.pending[id] == nil,
                          let input = b["input"] as? [String: Any] else { continue }
                    state.order.append(id)
                    state.pending[id] = RunningCommand(
                        id: id,
                        command: input["command"] as? String ?? "",
                        description: input["description"] as? String ?? "",
                        startedAt: ts
                    )
                case "tool_result":
                    guard type == "user", let id = b["tool_use_id"] as? String else { continue }
                    if let taskID = state.stopCalls.removeValue(forKey: id) {
                        // 중지된 작업에는 완료 알림이 오지 않으므로 중지 호출이 성공하면 끝난 것으로 본다.
                        if b["is_error"] as? Bool != true, let target = state.taskToolUse.removeValue(forKey: taskID) {
                            state.pending[target] = nil
                        }
                    } else if let taskID = background?["backgroundTaskId"] as? String, state.pending[id] != nil {
                        // 백그라운드로 넘어갔을 뿐 아직 끝나지 않았다.
                        state.pending[id]?.isBackground = true
                        state.pending[id]?.outputPath = background?["backgroundOutputPath"] as? String ?? ""
                        state.taskToolUse[taskID] = id
                    } else {
                        state.pending[id] = nil
                    }
                default:
                    break
                }
            }
        }
        state.order.removeAll { state.pending[$0] == nil }
        state.taskToolUse = state.taskToolUse.filter { state.pending[$0.value] != nil }
    }

    /// 완료 알림 줄에 든 `<tool-use-id>…</tool-use-id>` 값들.
    private static func notifiedToolUseIDs(in line: UnsafeRawBufferPointer) -> [String] {
        var ids: [String] = []
        var rest = line
        while let base = rest.baseAddress,
              let hit = mNotifiedToolUse.withUnsafeBytes({ memmem(base, rest.count, $0.baseAddress, $0.count) }) {
            let start = UnsafeRawPointer(hit) + mNotifiedToolUse.count
            let remaining = base.distance(to: base + rest.count) - base.distance(to: start)
            let value = UnsafeRawBufferPointer(start: start, count: remaining)
            let id = value.prefix { $0 != UInt8(ascii: "<") }
            ids.append(String(decoding: id, as: UTF8.self))
            rest = UnsafeRawBufferPointer(start: start, count: remaining)
        }
        return ids
    }

    /// 출력 파일의 비어 있지 않은 마지막 줄.
    private static func lastLine(ofFile path: String) -> String? {
        guard !path.isEmpty, let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return nil }
        let start = size > 4096 ? size - 4096 : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        return lastLine(ofText: String(decoding: data, as: UTF8.self))
    }

    /// 출력의 비어 있지 않은 마지막 줄. 진행 표시(`\r`)로 덮어쓴 줄은 마지막 상태만 남긴다.
    static func lastLine(ofText text: String) -> String? {
        let line = text
            .split(whereSeparator: { $0 == "\n" })
            .lazy
            .map { $0.split(separator: "\r").last.map(String.init) ?? "" }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        return line.map { TranscriptParser.oneLine(stripANSI($0), limit: 200) }
    }

    private static func stripANSI(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
    }

    // MARK: - 프로세스

    /// 세션 프로세스가 띄운 셸(`zsh -c …`) 아래의 프로그램들. 셸 자체와 MCP 서버처럼
    /// 셸을 거치지 않은 자식은 뺀다. 가장 안쪽(자식이 없는) 프로세스를 시작 순서대로 돌려준다.
    ///
    /// Codex처럼 명령을 셸 없이 바로 자식으로 띄우면 `throughShells` 를 끄고, 세션 프로세스의 다른 자식
    /// (MCP 서버 등)이 섞이지 않게 `startedAfter` 이후에 뜬 프로세스만 고른다.
    static func processes(under sessionPID: Int32, throughShells: Bool = true, startedAfter: Date? = nil) -> [ShellProcess] {
        let all = allProcesses()
        var children: [Int32: [kinfo_proc]] = [:]
        for p in all {
            children[p.kp_eproc.e_ppid, default: []].append(p)
        }

        var found: [ShellProcess] = []
        func walk(_ pid: Int32, depth: Int) {
            guard depth < 16 else { return }
            for child in children[pid] ?? [] {
                let cpid = child.kp_proc.p_pid
                let name = processName(child)
                let kids = children[cpid] ?? []
                let started = startTime(child)
                if let startedAfter, let started, started < startedAfter { continue }
                if !isShell(name) && kids.isEmpty {
                    found.append(ShellProcess(pid: cpid, name: name, startedAt: started))
                }
                walk(cpid, depth: depth + 1)
            }
        }
        if throughShells {
            for shell in children[sessionPID] ?? [] where isShell(processName(shell)) {
                walk(shell.kp_proc.p_pid, depth: 0)
            }
        } else {
            walk(sessionPID, depth: 0)
        }
        return found.sorted { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) }
    }

    private static let shellNames: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "ksh"]

    private static func isShell(_ name: String) -> Bool {
        shellNames.contains(name.hasPrefix("-") ? String(name.dropFirst()) : name)
    }

    static func processName(_ p: kinfo_proc) -> String {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(p.kp_proc.p_pid, &buffer, UInt32(buffer.count)) > 0 {
            return (String(cString: buffer) as NSString).lastPathComponent
        }
        var comm = p.kp_proc.p_comm
        return withUnsafeBytes(of: &comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static func startTime(_ p: kinfo_proc) -> Date? {
        let tv = p.kp_proc.p_starttime
        guard tv.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000)
    }

    static func allProcesses() -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        // 두 호출 사이에 프로세스가 늘 수 있어 여유를 둔다.
        size += size / 8
        let stride = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
        guard sysctl(&mib, UInt32(mib.count), &procs, &size, nil, 0) == 0 else { return [] }
        return Array(procs.prefix(size / stride))
    }
}
