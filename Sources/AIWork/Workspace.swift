import AppKit
import Foundation
import Observation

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
        guard let live else { return .watch }
        if ManagedSessions.ids.contains(live.sessionId) { return .managed }
        guard live.source == .claude, !live.isDetached,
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

/// 이 앱이 띄운 작업 세션 ID들 (프로젝트의 workSessions). 관리 수준과 알림 중복 방지에 쓴다.
@MainActor
enum ManagedSessions {
    static var ids: Set<String> = []
}
