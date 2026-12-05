import AppKit
import Foundation
import Observation

/// 사용자가 만든 프로젝트: 이름 하나에 작업 디렉터리 여러 개.
/// 세션의 작업 폴더(cwd)가 어느 작업 디렉터리 아래에 있으면 그 프로젝트의 세션이 된다.
struct Project: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var folders: [String]

    /// `path` 가 이 프로젝트의 작업 디렉터리이거나 그 아래이면, 가장 길게 맞는 작업 디렉터리의 길이.
    func matchLength(of path: String) -> Int? {
        folders
            .filter { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
            .map(\.count)
            .max()
    }
}

/// 세션을 관리하는 정도. 같은 목록 안에서 배지로만 구분한다.
enum ManagementLevel {
    /// 밖에서 띄운 세션: 상태·대화·알림만
    case watch
    /// tterm 세션: 입력을 보내고 터미널로 이동
    case interact
    /// 앱이 띄운 세션: 완료 신호·자동 종료·리뷰 루프 (작업 기능이 들어오면 쓰인다)
    case managed

    var title: String {
        switch self {
        case .watch: return "관찰"
        case .interact: return "개입"
        case .managed: return "관리"
        }
    }

    var help: String {
        switch self {
        case .watch: return "밖에서 띄운 세션입니다. 상태와 대화를 보고 알림을 받습니다."
        case .interact: return "tterm에서 열린 세션입니다. 이 앱에서 입력을 보내고 터미널로 이동할 수 있습니다."
        case .managed: return "이 앱이 띄운 세션입니다. 완료 신호, 자동 종료, 리뷰 루프가 붙습니다."
        }
    }

    @MainActor static func of(_ live: LiveSession?) -> ManagementLevel {
        guard let live, live.source == .claude, !live.isDetached,
              let bundlePath = live.host?.bundlePath, isTterm(bundlePath: bundlePath) else { return .watch }
        return .interact
    }

    @MainActor private static var ttermBundles: [String: Bool] = [:]

    @MainActor private static func isTterm(bundlePath: String) -> Bool {
        if let known = ttermBundles[bundlePath] { return known }
        let result = Bundle(path: bundlePath)?.bundleIdentifier == TerminalLauncher.ttermBundleID
        ttermBundles[bundlePath] = result
        return result
    }
}

/// 프로젝트 목록. `~/Library/Application Support/AIWork/projects.json` 에 저장한다.
@Observable
final class ProjectStore {
    private(set) var projects: [Project] = []

    @ObservationIgnored private let fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("AIWork", isDirectory: true).appendingPathComponent("projects.json")
    }()

    init() {
        if let data = try? Data(contentsOf: fileURL),
           let list = try? JSONDecoder().decode([Project].self, from: data) {
            projects = list
        }
    }

    /// 작업 폴더가 속한 프로젝트. 여러 프로젝트에 걸치면 더 깊은(긴) 작업 디렉터리를 가진 쪽.
    func project(forPath path: String?) -> Project? {
        guard let path else { return nil }
        return projects
            .compactMap { p in p.matchLength(of: path).map { (p, $0) } }
            .max { $0.1 < $1.1 }?.0
    }

    @discardableResult
    func add(name: String, folders: [String]) -> Project {
        let project = Project(name: name, folders: folders)
        projects.append(project)
        save()
        return project
    }

    func rename(_ id: Project.ID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[i].name = name
        save()
    }

    func addFolders(_ folders: [String], to id: Project.ID) {
        guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
        for f in folders where !projects[i].folders.contains(f) { projects[i].folders.append(f) }
        save()
    }

    func removeFolder(_ folder: String, from id: Project.ID) {
        guard let i = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[i].folders.removeAll { $0 == folder }
        save()
    }

    /// 목록에서만 뺀다. 세션 기록이나 폴더는 건드리지 않는다.
    func remove(_ id: Project.ID) {
        projects.removeAll { $0.id == id }
        save()
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(projects).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("AIWork: 프로젝트 저장 실패: \(error.localizedDescription)")
        }
    }

    /// 폴더 고르기 창. 고른 폴더 경로들 (취소하면 빈 배열).
    @MainActor
    static func pickFolders(message: String) -> [String] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = message
        panel.prompt = "추가"
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.map(\.path)
    }
}
