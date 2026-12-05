import Foundation

/// 단계별로 어떤 AI 를 쓸지 (설정 화면에서 고름). 작업 세션은 항상 Claude Code (모델만 고름).
enum AIProvider: String, CaseIterable, Identifiable {
    case claude, codex
    var id: String { rawValue }
    var label: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        }
    }
}

enum AIStage: String, CaseIterable, Identifiable {
    /// 문서 분석 + 문서에 이어서 질문
    case analysis
    /// 계획 생성 + 계획에 이어서 질문
    case plan
    /// 적대적 코드 리뷰
    case review

    var id: String { rawValue }

    var label: String {
        switch self {
        case .analysis: return "문서 분석"
        case .plan: return "계획 생성"
        case .review: return "코드 리뷰"
        }
    }

    nonisolated var providerKey: String { "stage.\(rawValue).provider" }
    /// 리뷰는 예전 설정 키를 그대로 쓴다
    nonisolated var modelKey: String { self == .review ? "reviewModel" : "stage.\(rawValue).model" }

    nonisolated var provider: AIProvider {
        UserDefaults.standard.string(forKey: providerKey).flatMap(AIProvider.init) ?? .claude
    }

    /// 비우면 기본 모델 (Claude: 설정의 Claude 모델, Codex: ~/.codex/config.toml)
    nonisolated var model: String? {
        UserDefaults.standard.string(forKey: modelKey).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 작업 세션(터미널의 claude) 모델 — 비우면 설정의 Claude 모델
    nonisolated static let workModelKey = "stage.work.model"
}
