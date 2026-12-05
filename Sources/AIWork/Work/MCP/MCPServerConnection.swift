import Foundation
import MCP
import System

/// MCP 서버 하나와의 연결. stdio(로컬 프로세스) / HTTP 를 모두 지원한다.
@MainActor
final class MCPServerConnection: ObservableObject, Identifiable {
    enum Status: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    let name: String
    let config: MCPServerConfig
    var id: String { name }

    @Published private(set) var status: Status = .disconnected
    @Published private(set) var tools: [Tool] = []
    @Published private(set) var serverTitle: String?

    private var client: Client?
    private var process: Process?
    private let stderrBuffer = StderrBuffer()

    init(name: String, config: MCPServerConfig) {
        self.name = name
        self.config = config
    }

    /// 연결 단계 표시용 (mcp-check 에서 사용)
    var onStep: ((String) -> Void)?

    func connect(timeout: Double = 30) async {
        await disconnect()
        status = .connecting
        do {
            onStep?(config.transport == .stdio ? "서버 프로세스 시작" : "HTTP 연결 준비")
            let transport = try makeTransport()
            onStep?("initialize 요청 → 응답 대기 (최대 \(Int(timeout))초)")
            let client = Client(name: "MyDog", version: "0.1.0")
            let initResult = try await withTimeout(seconds: timeout) {
                try await client.connect(transport: transport)
            }
            self.client = client
            serverTitle = initResult.serverInfo.name
            onStep?("initialize 완료 → tools/list 요청")

            var all: [Tool] = []
            var cursor: String?
            repeat {
                let page = try await withTimeout(seconds: timeout) { [cursor] in
                    try await client.listTools(cursor: cursor)
                }
                all += page.tools
                cursor = page.nextCursor
            } while cursor != nil
            tools = all
            status = .connected
        } catch {
            var message = error.localizedDescription
            let stderr = stderrBuffer.tail
            if !stderr.isEmpty { message += "\n\n[stderr]\n" + stderr }
            await disconnect()
            status = .failed(message)
        }
    }

    func disconnect() async {
        if let client { await client.disconnect() }
        client = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        tools = []
        status = .disconnected
    }

    /// 도구를 호출하고 결과를 Claude 에게 넘길 텍스트로 변환한다.
    func callTool(name: String, arguments: [String: Value]?) async throws -> (text: String, isError: Bool) {
        guard let client else { throw MCPAppError.notConnected(self.name) }
        let result: (content: [Tool.Content], isError: Bool?) =
            try await client.callTool(name: name, arguments: arguments)
        let text = result.content.map(Self.describe).joined(separator: "\n")
        return (text.isEmpty ? "(빈 결과)" : text, result.isError ?? false)
    }

    // MARK: - Transport

    private func makeTransport() throws -> any Transport {
        switch config.transport {
        case .http:
            guard let rawURL = config.url else { throw MCPAppError.invalidConfig("\(name): url 이 없습니다.") }
            let url = try resolved(rawURL)
            guard let endpoint = URL(string: url) else { throw MCPAppError.invalidConfig("\(name): url 형식이 잘못됐습니다.") }
            var headers: [String: String] = [:]
            for (k, v) in config.headers ?? [:] { headers[k] = try resolved(v) }
            return HTTPClientTransport(endpoint: endpoint, requestModifier: { request in
                var r = request
                for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
                return r
            })

        case .stdio:
            guard let command = config.command else { throw MCPAppError.invalidConfig("\(name): command 가 없습니다.") }
            let args = try (config.args ?? []).map(resolved)
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = ShellEnvironment.loginPATH
            for (k, v) in config.env ?? [:] { env[k] = try resolved(v) }

            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = [try resolved(command)] + args
            p.environment = env

            let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
            p.standardInput = stdin
            p.standardOutput = stdout
            p.standardError = stderr
            let buffer = stderrBuffer
            buffer.reset()
            stderr.fileHandleForReading.readabilityHandler = { handle in
                buffer.append(handle.availableData)
            }
            try p.run()
            process = p

            return StdioTransport(
                input: FileDescriptor(rawValue: stdout.fileHandleForReading.fileDescriptor),
                output: FileDescriptor(rawValue: stdin.fileHandleForWriting.fileDescriptor)
            )
        }
    }

    private func resolved(_ text: String) throws -> String {
        let r = Placeholder.resolve(text, lookup: Placeholder.lookup)
        if !r.missing.isEmpty {
            throw MCPAppError.missingSecrets(r.missing.sorted())
        }
        return r.value
    }

    private static func describe(_ content: Tool.Content) -> String {
        switch content {
        case .text(let text, _, _):
            return text
        case .image(_, let mimeType, _, _):
            return "[이미지: \(mimeType)]"
        case .audio(_, let mimeType, _, _):
            return "[오디오: \(mimeType)]"
        case .resource(let resource, _, _):
            return resource.text ?? "[리소스: \(resource.uri)]"
        default:
            return "[지원하지 않는 콘텐츠]"
        }
    }
}

enum MCPAppError: LocalizedError {
    case notConnected(String)
    case invalidConfig(String)
    case missingSecrets([String])
    case timeout

    var errorDescription: String? {
        switch self {
        case .notConnected(let n): return "\(n) 서버가 연결되어 있지 않습니다."
        case .invalidConfig(let m): return m
        case .missingSecrets(let names):
            return "비밀값이 설정되지 않았습니다: \(names.joined(separator: ", "))\n설정(⌘,)에서 입력하세요."
        case .timeout: return "서버 응답 시간이 초과됐습니다. 서버가 시작 중 멈췄거나, stdout 에 MCP 가 아닌 출력을 하고 있을 수 있습니다."
        }
    }
}

/// stderr 마지막 몇 KB 만 보관 (연결 실패 원인 표시용).
final class StderrBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit = 4096

    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(chunk)
        if data.count > limit { data = data.suffix(limit) }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        data.removeAll()
    }

    var tail: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 제한 시간이 지나면 작업 종료를 기다리지 않고 바로 timeout 오류를 던진다.
/// (취소에 반응하지 않는 작업이 있어도 멈추지 않도록 task group 대신 continuation 을 사용)
func withTimeout<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let once = OnceFlag()
    return try await withCheckedThrowingContinuation { continuation in
        let work = Task {
            do {
                let value = try await operation()
                if once.claim() { continuation.resume(returning: value) }
            } catch {
                if once.claim() { continuation.resume(throwing: error) }
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if once.claim() {
                work.cancel()
                continuation.resume(throwing: MCPAppError.timeout)
            }
        }
    }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
