import Foundation
import Observation

/// 디스크를 읽는 순수 함수 모음 (백그라운드에서 호출).
enum Scanner {
    static let claudeDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude")
    static let projectsDir = claudeDir.appendingPathComponent("projects")
    static let sessionsDir = claudeDir.appendingPathComponent("sessions")
    static let codexDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex")
    static let codexSessionsDir = codexDir.appendingPathComponent("sessions")
    static let codexIndexFile = codexDir.appendingPathComponent("session_index.jsonl")

    /// Claude와 Codex의 세션 기록을 모두 요약한다 (키는 기록 파일 경로).
    static func scanAll(cache: [String: SessionSummary]) -> [String: SessionSummary] {
        scanProjects(cache: cache).merging(scanCodex(cache: cache)) { a, _ in a }
    }

    /// `~/.codex/sessions/<년>/<월>/<일>/rollout-*.jsonl` 을 요약한다.
    static func scanCodex(cache: [String: SessionSummary]) -> [String: SessionSummary] {
        var result: [String: SessionSummary] = [:]
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(
            at: codexSessionsDir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return result }

        let titles = codexTitles()
        for case let file as URL in walker where file.pathExtension == "jsonl" {
            guard let values = try? file.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let mtime = values.contentModificationDate ?? .distantPast
            let size = Int64(values.fileSize ?? 0)
            var s: SessionSummary
            if let cached = cache[file.path], cached.modifiedAt == mtime, cached.size == size {
                s = cached
            } else {
                s = CodexTranscriptParser.summary(url: file, modifiedAt: mtime, size: size)
            }
            // 제목은 기록 파일이 아니라 색인에 있어 따로 바뀔 수 있으므로 매번 다시 붙인다.
            s.title = titles[s.sessionId]
            result[file.path] = s
        }
        return result
    }

    /// `session_index.jsonl` 의 세션 ID → 제목. 같은 ID가 여러 번 나오면 마지막 줄이 이긴다.
    private static func codexTitles() -> [String: String] {
        guard let data = try? Data(contentsOf: codexIndexFile, options: .mappedIfSafe) else { return [:] }
        var titles: [String: String] = [:]
        for line in data.split(separator: 0x0A) {
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let id = obj["id"] as? String,
                  let name = obj["thread_name"] as? String, !name.isEmpty else { continue }
            titles[id] = name
        }
        return titles
    }

    /// 모든 프로젝트의 세션 기록을 요약한다. 크기와 수정 시각이 그대로인 파일은 캐시를 재사용한다.
    static func scanProjects(cache: [String: SessionSummary]) -> [String: SessionSummary] {
        let fm = FileManager.default
        var result: [String: SessionSummary] = [:]
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]

        guard let projects = try? fm.contentsOfDirectory(
            at: projectsDir, includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return result }

        for dir in projects {
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)
            else { continue }

            for file in files where file.pathExtension == "jsonl" {
                guard let values = try? file.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true else { continue }
                let mtime = values.contentModificationDate ?? .distantPast
                let size = Int64(values.fileSize ?? 0)
                if let cached = cache[file.path], cached.modifiedAt == mtime, cached.size == size {
                    result[file.path] = cached
                } else {
                    result[file.path] = TranscriptParser.summary(
                        url: file, projectDir: dir.lastPathComponent, modifiedAt: mtime, size: size
                    )
                }
            }
        }
        return result
    }

    /// 실행 중인 세션. `<pid>.json` 만 읽고(같은 폴더의 키 파일은 건드리지 않는다) 죽은 프로세스는 제외한다.
    static func liveSessions() -> [String: LiveSession] {
        var result: [String: LiveSession] = [:]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: sessionsDir, includingPropertiesForKeys: nil
        ) else { return result }

        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let pid = (obj["pid"] as? NSNumber)?.int32Value,
                  let sessionId = obj["sessionId"] as? String,
                  isAlive(pid) else { continue }
            let started = (obj["startedAt"] as? NSNumber).map {
                Date(timeIntervalSince1970: $0.doubleValue / 1000)
            }
            result[sessionId] = LiveSession(
                pid: pid,
                sessionId: sessionId,
                cwd: obj["cwd"] as? String ?? "",
                name: obj["name"] as? String ?? "",
                status: obj["status"] as? String ?? "",
                kind: obj["kind"] as? String ?? "",
                startedAt: started,
                host: TerminalLauncher.host(of: pid)
            )
        }
        return result
    }

    /// 열린 Claude 세션과 Codex CLI 세션.
    static func allLiveSessions(summaries: [String: SessionSummary]) -> [String: LiveSession] {
        liveSessions().merging(CodexActivity.liveSessions(summaries: summaries)) { claude, _ in claude }
    }

    /// 열린 세션마다 아직 끝나지 않은 Bash 명령과 그 아래의 프로그램을 채운다.
    static func attachShellActivity(
        _ live: [String: LiveSession], summaries: [String: SessionSummary]
    ) -> [String: LiveSession] {
        var files: [String: URL] = [:]
        for s in summaries.values where live[s.sessionId]?.source == s.source {
            if let url = s.fileURL { files[s.sessionId] = url }
        }
        var result = live
        // 공용 데몬 아래의 프로그램은 어느 세션의 것인지 가릴 수 없으므로, 데몬 안에서 명령을
        // 실행 중인 세션이 하나뿐일 때만 보여 준다.
        var daemonBusy: [Int32: Int] = [:]
        // 백그라운드 명령은 세션이 대기 중일 때도 돌 수 있어 상태와 관계없이 본다.
        for (sid, var l) in live {
            switch l.source {
            case .claude:
                if let url = files[sid] { l.commands = ShellActivity.runningCommands(transcript: url, since: l.startedAt) }
                if !l.commands.isEmpty { l.processes = ShellActivity.processes(under: l.pid) }
            case .codex:
                if let url = files[sid] {
                    let activity = CodexActivity.activity(rollout: url, since: l.startedAt)
                    l.commands = activity.commands
                    l.status = activity.busy ? "busy" : "idle"
                }
                if !l.commands.isEmpty {
                    // Codex는 명령을 셸 없이 바로 자식으로 띄우므로, 명령이 시작된 뒤에 뜬 자식만 본다.
                    let earliest = l.commands.compactMap(\.startedAt).min()
                    if let root = l.commandRootPID { daemonBusy[root, default: 0] += 1 }
                    l.processes = ShellActivity.processes(
                        under: l.commandRootPID ?? l.pid, throughShells: false,
                        startedAfter: earliest?.addingTimeInterval(-2)
                    )
                    // Codex 자신의 보조 프로세스(codex-code-mode-host 등)는 명령이 아니다.
                    l.processes.removeAll { $0.name.hasPrefix("codex") }
                    // 제어를 돌려준 명령을 Codex가 다시 확인하지 않고 끝내면 기록에 끝이 남지 않는다.
                    // 돌고 있는 프로그램이 하나도 없으면 끝난 것으로 본다.
                    if l.processes.isEmpty { l.commands.removeAll { $0.isBackground } }
                }
            }
            result[sid] = l
        }
        for (sid, l) in result {
            if let root = l.commandRootPID, daemonBusy[root, default: 0] > 1 { result[sid]?.processes = [] }
        }
        return result
    }

    private static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// 요약과 열린 세션을 합쳐 화면에 보일 목록을 만든다 (열린 세션 먼저, 그다음 최근순).
    static func merge(_ summaries: [String: SessionSummary], live: [String: LiveSession]) -> [SessionSummary] {
        var list = Array(summaries.values)
        let known = Set(list.map(\.sessionId))
        // 막 연 세션은 기록에 브랜치가 아직 없으므로 작업 폴더의 HEAD 에서 읽어 채운다.
        for i in list.indices where list[i].gitBranch == nil && live[list[i].sessionId] != nil {
            if let cwd = list[i].cwd { list[i].gitBranch = Git.branchFromHEAD(URL(fileURLWithPath: cwd)) }
        }
        for (sid, l) in live where !known.contains(sid) && l.source == .claude {
            // 아직 한 번도 대화하지 않아 기록 파일이 없는 열린 세션.
            list.append(SessionSummary(
                id: "live:\(sid)",
                sessionId: sid,
                fileURL: nil,
                projectDir: projectKey(forPath: l.cwd),
                cwd: l.cwd.isEmpty ? nil : l.cwd,
                title: l.name.isEmpty ? nil : l.name,
                gitBranch: l.cwd.isEmpty ? nil : Git.branchFromHEAD(URL(fileURLWithPath: l.cwd)),
                startedAt: l.startedAt,
                modifiedAt: l.startedAt ?? Date(),
                size: 0
            ))
        }
        list.sort { a, b in
            let la = live[a.sessionId] != nil, lb = live[b.sessionId] != nil
            if la != lb { return la }
            if a.modifiedAt != b.modifiedAt { return a.modifiedAt > b.modifiedAt }
            return a.id < b.id
        }
        return list
    }
}

@MainActor
@Observable
final class SessionStore {
    private(set) var sessions: [SessionSummary] = []
    private(set) var live: [String: LiveSession] = [:]
    private(set) var isLoading = true
    /// 휴지통으로 옮겨 달라고 요청된 세션들. ContentView가 선택을 정리한 뒤 바로 옮긴다.
    var pendingDelete: [SessionSummary] = []
    var errorMessage: String?

    @ObservationIgnored private var cache: [String: SessionSummary] = [:]
    @ObservationIgnored private var watcher: DirectoryWatcher?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var scanning = false
    @ObservationIgnored private var pending = false

    /// 프로젝트 목록. `source` 를 주면 그 도구의 세션이 있는 프로젝트만, 그 도구의 세션 수로 센다.
    func projects(for source: SessionSource? = nil) -> [ProjectGroup] {
        var groups: [String: (name: String, path: String, count: Int, latest: Date)] = [:]
        for s in sessions where source == nil || s.source == source {
            if var g = groups[s.projectDir] {
                g.count += 1
                if s.modifiedAt > g.latest {
                    g.latest = s.modifiedAt
                    if s.cwd != nil { g.name = s.projectName; g.path = s.projectPath }
                }
                groups[s.projectDir] = g
            } else {
                groups[s.projectDir] = (s.projectName, s.projectPath, 1, s.modifiedAt)
            }
        }
        return groups
            .map { ProjectGroup(id: $0.key, name: $0.value.name, path: $0.value.path, count: $0.value.count, latest: $0.value.latest) }
            .sorted { $0.latest > $1.latest }
    }

    func start() {
        guard watcher == nil else { return }
        Notifier.shared.start()
        watcher = DirectoryWatcher(paths: [
            Scanner.projectsDir.path, Scanner.sessionsDir.path, Scanner.codexSessionsDir.path,
        ]) { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        // 비정상 종료된 세션은 파일 변경 없이 사라지므로 주기적으로도 확인한다.
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    /// 휴지통으로 옮길 수 있는 세션만 고른다 (실행 중이거나 기록 파일이 없는 세션 제외).
    func deletable(_ sessions: [SessionSummary]) -> [SessionSummary] {
        sessions.filter { live[$0.sessionId] == nil && $0.fileURL != nil }
    }

    /// 세션 기록 파일과 같은 이름의 부속 폴더를 휴지통으로 옮긴다. 실행 중인 세션은 건너뛴다.
    func delete(_ sessions: [SessionSummary]) {
        let live = Scanner.liveSessions()
        let fm = FileManager.default
        var skipped: [String] = []
        var failures: [String] = []
        for session in sessions {
            guard let url = session.fileURL else { continue }
            guard live[session.sessionId] == nil else {
                skipped.append(session.displayTitle)
                continue
            }
            do {
                try fm.trashItem(at: url, resultingItemURL: nil)
                let sidecar = url.deletingPathExtension()
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: sidecar.path, isDirectory: &isDir), isDir.boolValue {
                    try fm.trashItem(at: sidecar, resultingItemURL: nil)
                }
            } catch {
                failures.append("\(session.displayTitle): \(error.localizedDescription)")
            }
        }
        var messages: [String] = []
        if !skipped.isEmpty {
            messages.append("실행 중인 세션은 삭제하지 않았습니다. 먼저 세션을 종료해 주세요.\n" + skipped.joined(separator: "\n"))
        }
        if !failures.isEmpty {
            messages.append("삭제하지 못했습니다.\n" + failures.joined(separator: "\n"))
        }
        if !messages.isEmpty { errorMessage = messages.joined(separator: "\n\n") }
        refresh()
    }

    func refresh() {
        if scanning {
            pending = true
            return
        }
        scanning = true
        let cache = self.cache
        Task.detached(priority: .userInitiated) {
            let summaries = Scanner.scanAll(cache: cache)
            let live = Scanner.attachShellActivity(Scanner.allLiveSessions(summaries: summaries), summaries: summaries)
            let merged = Scanner.merge(summaries, live: live)
            await MainActor.run {
                self.apply(cache: summaries, live: live, merged: merged)
            }
        }
    }

    private func apply(cache: [String: SessionSummary], live: [String: LiveSession], merged: [SessionSummary]) {
        self.cache = cache
        // 작업 중 → 대기로 바뀐 세션을 알린다 (Codex는 턴의 시작·끝 기록으로 상태를 정한다).
        for (sid, now) in live where (now.status == "idle" || now.needsInput) && self.live[sid]?.status == "busy"
            && !ManagedSessions.ids.contains(sid) {
            let session = merged.first { $0.sessionId == sid }
            Notifier.shared.sessionBecameIdle(
                now,
                needsInput: now.needsInput,
                title: session?.displayTitle ?? (now.name.isEmpty ? "\(now.source.title) 세션" : now.name),
                projectName: session?.projectName ?? (now.cwd as NSString).lastPathComponent
            )
        }
        if self.live != live { self.live = live }
        if self.sessions != merged { self.sessions = merged }
        if isLoading { isLoading = false }
        scanning = false
        if pending {
            pending = false
            refresh()
        }
    }
}
