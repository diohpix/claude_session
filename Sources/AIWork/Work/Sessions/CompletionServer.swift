import Foundation
import Network

/// 작업 세션의 완료 신호를 받는 로컬 HTTP 서버 (127.0.0.1 에만 열림).
///
/// 작업 세션의 claude 는 시스템 프롬프트에 따라, 요청받은 작업을 모두 끝냈을 때 다음을 실행한다.
/// ```
/// curl -s -m 2 -X POST http://127.0.0.1:<포트>/done/<세션 ID> --data-binary '<한 줄 요약>'
/// ```
/// MyDog 이 띄운 세션 ID 가 아니면 404 로 무시한다.
@MainActor
final class CompletionServer: ObservableObject {
    nonisolated static let portKey = "completionPort"
    nonisolated static let autoCloseKey = "autoCloseCompletedSessions"
    nonisolated static let defaultPort: UInt16 = 8766

    nonisolated static var port: UInt16 {
        let v = UserDefaults.standard.integer(forKey: portKey)
        return (1024...65535).contains(v) ? UInt16(v) : defaultPort
    }

    /// 완료 신호를 받으면 claude 가 대기 상태가 될 때 자동으로 종료할지 (기본: 켬)
    nonisolated static var autoClose: Bool {
        UserDefaults.standard.object(forKey: autoCloseKey) as? Bool ?? true
    }

    @Published private(set) var listeningPort: UInt16?
    @Published private(set) var error: String?

    /// (세션 ID, 요약) → 알고 있는 세션이면 true
    var onDone: (String, String) -> Bool = { _, _ in false }

    private var listener: NWListener?

    func start() {
        stop()
        let port = Self.port
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in self?.handle(conn) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .ready:
                        self?.listeningPort = port
                        self?.error = nil
                    case .failed(let e):
                        self?.listeningPort = nil
                        self?.error = "완료 신호 포트 \(port) 를 열지 못했습니다: \(e.localizedDescription)"
                    default: break
                    }
                }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            self.error = "완료 신호 포트 \(port) 를 열지 못했습니다: \(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        listeningPort = nil
    }

    // MARK: - HTTP

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .main)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { conn.cancel(); return }
                var buffer = buffer
                if let data { buffer.append(data) }
                if let request = Self.parse(buffer) {
                    self.respond(conn, request)
                } else if done || error != nil || buffer.count > 256 * 1024 {
                    self.reply(conn, status: "400 Bad Request", body: "bad request")
                } else {
                    self.receive(conn, buffer: buffer)
                }
            }
        }
    }

    private struct Request {
        var method: String
        var path: String
        var body: String
    }

    /// 헤더와 Content-Length 만큼의 본문이 다 오면 요청을 돌려준다.
    private static func parse(_ data: Data) -> Request? {
        guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[..<sep.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return Request(method: "", path: "", body: "") }
        var length = 0
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2, kv[0].lowercased() == "content-length" {
                length = Int(kv[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let bodyData = data[sep.upperBound...]
        guard bodyData.count >= length else { return nil }
        return Request(method: String(parts[0]), path: String(parts[1]),
                       body: String(decoding: bodyData.prefix(length), as: UTF8.self))
    }

    private func respond(_ conn: NWConnection, _ req: Request) {
        // POST /done/<세션 ID>
        let comps = req.path.split(separator: "?")[0].split(separator: "/")
        guard req.method == "POST", comps.count == 2, comps[0] == "done" else {
            reply(conn, status: "404 Not Found", body: "not found")
            return
        }
        let sessionID = String(comps[1]).lowercased()
        let summary = req.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if onDone(sessionID, String(summary.prefix(500))) {
            reply(conn, status: "200 OK", body: "ok")
        } else {
            reply(conn, status: "404 Not Found", body: "unknown session")
        }
    }

    private func reply(_ conn: NWConnection, status: String, body: String) {
        let text = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        conn.send(content: Data(text.utf8), completion: .contentProcessed { _ in conn.cancel() })
    }
}
