import Foundation

/// 자식 프로세스 stderr 의 마지막 몇 KB 만 보관 (실패 원인 표시용).
final class StderrBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit = 4096

    /// 파이프에 들어오는 내용을 끝(EOF)까지 모은다.
    /// EOF 뒤에는 파이프가 계속 "읽을 수 있음" 상태라, 핸들러를 떼지 않으면 빈 데이터로 끝없이 불려 CPU 를 다 쓴다.
    func collect(from pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                self.append(chunk)
            }
        }
    }

    private func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(chunk)
        if data.count > limit { data = data.suffix(limit) }
    }

    var tail: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
