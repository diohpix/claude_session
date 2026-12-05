import Foundation
import Security

/// 토큰·API 키를 macOS Keychain(generic password)에 저장한다.
/// 값은 파일이나 UserDefaults 에 남지 않는다.
enum Keychain {
    static let service = "AI Work"
    /// 예전 이름으로 저장된 항목. 처음 읽을 때 새 이름으로 옮긴다.
    private static let legacyService = "MyDog"

    /// 한 번 읽은 값은 메모리에 둔다 (읽을 때마다 Keychain 이 묻지 않도록). 저장·삭제하면 갱신.
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String?] = [:]

    static func get(account: String) -> String? {
        cacheLock.lock()
        if let cached = cache[account] { cacheLock.unlock(); return cached }
        cacheLock.unlock()
        var value = read(account: account, service: service)
        if value == nil, let legacy = read(account: account, service: legacyService) {
            set(legacy, account: account)
            value = legacy
        }
        cacheLock.lock(); cache[account] = .some(value); cacheLock.unlock()
        return value
    }

    private static func read(account: String, service: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func set(_ value: String, account: String) -> Bool {
        delete(account: account)
        guard !value.isEmpty else { return true }
        defer { cacheLock.lock(); cache[account] = nil; cacheLock.unlock() }
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
        ]
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        cacheLock.lock(); cache[account] = nil; cacheLock.unlock()
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    static func has(account: String) -> Bool { get(account: account)?.isEmpty == false }
}
