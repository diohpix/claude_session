import Foundation

/// 작업 디렉터리의 git 정보 (변경된 파일, diff, 커밋·푸시).
enum Git {
    struct FileChange: Identifiable, Hashable {
        var id: String { path }
        var path: String
        /// 바이너리면 nil
        var added: Int?
        var removed: Int?
        var isNew: Bool
    }

    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// 현재 브랜치를 HEAD 파일에서 바로 읽는다 (프로세스를 띄우지 않아 목록 갱신 때 써도 된다).
    /// 하위 폴더면 위로 올라가며 저장소를 찾고, worktree 의 `.git` 파일도 따라간다.
    /// 브랜치가 아니면 커밋 앞 7자리, 저장소가 아니면 nil.
    static func branchFromHEAD(_ dir: URL) -> String? {
        let fm = FileManager.default
        var current = dir.standardizedFileURL
        while true {
            let dotGit = current.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                var gitDir = dotGit
                if !isDir.boolValue {
                    // worktree·submodule: "gitdir: <경로>"
                    guard let text = try? String(contentsOf: dotGit, encoding: .utf8),
                          let line = text.split(separator: "\n").first, line.hasPrefix("gitdir: ") else { return nil }
                    let path = String(line.dropFirst("gitdir: ".count)).trimmingCharacters(in: .whitespaces)
                    gitDir = path.hasPrefix("/") ? URL(fileURLWithPath: path) : current.appendingPathComponent(path)
                }
                guard let head = try? String(contentsOf: gitDir.appendingPathComponent("HEAD"), encoding: .utf8)
                else { return nil }
                let line = head.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.hasPrefix("ref: refs/heads/") { return String(line.dropFirst("ref: refs/heads/".count)) }
                return line.isEmpty ? nil : String(line.prefix(7))
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return nil }
            current = parent
        }
    }

    /// 현재 HEAD 커밋 (git 저장소가 아니거나 커밋이 없으면 nil)
    static func head(_ dir: URL) -> String? {
        guard let out = try? run(["rev-parse", "HEAD"], in: dir) else { return nil }
        let sha = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    /// base 커밋 대비 변경 (커밋된 것 + 작업 트리) + 추적하지 않는 새 파일
    static func changes(_ dir: URL, base: String) throws -> [FileChange] {
        var result: [FileChange] = []
        let numstat = try run(["diff", "--numstat", base], in: dir)
        for line in numstat.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2)
            guard parts.count == 3 else { continue }
            result.append(FileChange(path: String(parts[2]), added: Int(parts[0]), removed: Int(parts[1]), isNew: false))
        }
        let newFiles = try run(["diff", "--name-only", "--diff-filter=A", base], in: dir)
            .split(separator: "\n").map(String.init)
        for i in result.indices where newFiles.contains(result[i].path) { result[i].isNew = true }
        for path in try untracked(dir) {
            let lines = (try? String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8)).map(lineCount)
            result.append(FileChange(path: path, added: lines, removed: 0, isNew: true))
        }
        return result
    }

    /// 리뷰용 diff 텍스트 (새 파일은 내용 포함). 너무 길면 자른다.
    static func diffText(_ dir: URL, base: String, limit: Int = 300_000) throws -> String {
        var text = try run(["diff", base], in: dir)
        for path in try untracked(dir) {
            let body = (try? String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8)) ?? "(읽을 수 없는 파일)"
            text += "\n--- /dev/null\n+++ b/\(path)  (새 파일, 아직 git 에 추가되지 않음)\n"
            text += lines(body).map { "+" + $0 }.joined(separator: "\n") + "\n"
        }
        if text.count > limit {
            text = String(text.prefix(limit)) + "\n\n… (diff 가 길어 잘렸습니다. 나머지는 파일을 직접 읽으세요)"
        }
        return text
    }

    /// 끝의 줄바꿈은 빈 줄로 세지 않는다
    static func lines(_ text: String) -> [Substring] {
        var l = text.split(separator: "\n", omittingEmptySubsequences: false)
        if l.last?.isEmpty == true { l.removeLast() }
        return l
    }

    static func lineCount(_ text: String) -> Int { lines(text).count }

    static func untracked(_ dir: URL) throws -> [String] {
        try run(["ls-files", "--others", "--exclude-standard"], in: dir).split(separator: "\n").map(String.init)
    }

    /// 모든 변경을 스테이징해 커밋하고 새 커밋 해시를 돌려준다.
    static func commitAll(_ dir: URL, message: String) throws -> String {
        _ = try run(["add", "-A"], in: dir)
        _ = try run(["commit", "-m", message], in: dir)
        return head(dir) ?? ""
    }

    static func push(_ dir: URL) throws -> String {
        try run(["push"], in: dir, includeStderr: true)
    }

    static func currentBranch(_ dir: URL) -> String? {
        (try? run(["rev-parse", "--abbrev-ref", "HEAD"], in: dir))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    static func run(_ args: [String], in dir: URL, includeStderr: Bool = false) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir.path] + args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ShellEnvironment.loginPATH
        env["GIT_TERMINAL_PROMPT"] = "0"
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        // 출력이 커도 막히지 않도록 끝날 때까지 읽는다
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(message: "git \(args.first ?? "") 실패: \(msg.isEmpty ? "종료 코드 \(p.terminationStatus)" : msg)")
        }
        return String(decoding: includeStderr ? data + errData : data, as: UTF8.self)
    }
}
