import Foundation
import SwiftUI

/// mcp.json 을 읽고 서버 연결들을 관리한다.
@MainActor
final class MCPHub: ObservableObject {
    static let configPathKey = "mcpConfigPath"

    @Published private(set) var servers: [MCPServerConnection] = []
    @Published private(set) var configError: String?
    /// mcp.json 에서 `${NAME}` 으로 참조된 비밀값 이름들.
    @Published private(set) var requiredSecrets: [String] = []
    @Published private(set) var documentRules: [DocumentRule] = []

    var configPath: String {
        get { UserDefaults.standard.string(forKey: Self.configPathKey) ?? Self.defaultConfigPath }
        set { UserDefaults.standard.set(newValue, forKey: Self.configPathKey) }
    }

    static var defaultConfigPath: String {
        let cwd = FileManager.default.currentDirectoryPath + "/mcp.json"
        if FileManager.default.fileExists(atPath: cwd) { return cwd }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let own = support.appendingPathComponent("AIWork/mcp.json").path
        // 아직 없으면 MyDog 에서 쓰던 설정을 그대로 읽는다.
        let myDog = support.appendingPathComponent("MyDog/mcp.json").path
        if !FileManager.default.fileExists(atPath: own), FileManager.default.fileExists(atPath: myDog) { return myDog }
        return own
    }

    func reload() async {
        for s in servers { await s.disconnect() }
        servers = []
        requiredSecrets = []
        documentRules = []
        do {
            let file = try MCPConfigFile.load(from: configPath)
            servers = file.mcpServers
                .sorted { $0.key < $1.key }
                .map { MCPServerConnection(name: $0.key, config: $0.value) }
            requiredSecrets = Array(Set(file.mcpServers.values.flatMap(\.placeholderNames))).sorted()
            documentRules = file.documentRules ?? []
            configError = nil
        } catch {
            configError = "mcp.json 을 읽지 못했습니다 (\(configPath)): \(error.localizedDescription)"
        }
    }

    func connectAll() async {
        await withTaskGroup(of: Void.self) { group in
            for s in servers { group.addTask { await s.connect() } }
        }
    }

    func server(named name: String) -> MCPServerConnection? {
        servers.first { $0.name == name }
    }

    /// URL 에 맞는 문서 규칙과 도구 인자.
    func rule(for url: String) -> (rule: DocumentRule, arguments: [String: String])? {
        for rule in documentRules {
            if let args = rule.arguments(for: url) { return (rule, args) }
        }
        return nil
    }

    var connectedServers: [MCPServerConnection] {
        servers.filter { $0.status == .connected }
    }
}
