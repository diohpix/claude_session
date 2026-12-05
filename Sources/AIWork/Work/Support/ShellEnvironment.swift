import Foundation

/// Finder 에서 실행한 GUI 앱은 PATH 가 최소한이라 `npx`, `uvx` 등을 찾지 못한다.
/// 로그인 셸의 PATH 를 한 번 읽어서 stdio MCP 서버 실행에 사용한다.
enum ShellEnvironment {
    static let loginPATH: String = {
        let fallback = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-l", "-c", "printf %s \"$PATH\""]
        let out = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do {
            try p.run()
            // 셸 설정이 느리거나 멈춰도 5초 안에 포기한다.
            if done.wait(timeout: .now() + 5) == .timedOut {
                p.terminate()
                return fallback.joined(separator: ":")
            }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            if let path = String(data: data, encoding: .utf8), !path.isEmpty {
                var parts = path.split(separator: ":").map(String.init)
                for f in fallback where !parts.contains(f) { parts.append(f) }
                return parts.joined(separator: ":")
            }
        } catch {}
        return fallback.joined(separator: ":")
    }()
}
