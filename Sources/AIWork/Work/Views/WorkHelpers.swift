import SwiftUI

enum DocumentKind {
    case wiki, task, written, other

    init(url: String) {
        if url.isEmpty { self = .written; return }
        switch DoorayReference.parse(url) {
        case .wikiPage: self = .wiki
        case .task: self = .task
        case nil: self = .other
        }
    }

    var icon: String {
        switch self {
        case .wiki: return "book.closed"
        case .task: return "checklist"
        case .written: return "square.and.pencil"
        case .other: return "doc.text"
        }
    }

    var label: String {
        switch self {
        case .wiki: return "위키"
        case .task: return "업무"
        case .written: return "직접 작성"
        case .other: return "문서"
        }
    }
}

extension View {
    /// 스크린샷 스타일의 카드 배경
    func card(_ tint: Color? = nil) -> some View {
        self
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(tint.map { $0.opacity(0.12) } ?? Color(nsColor: .controlBackgroundColor))
            )
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
    }
}

func abbreviatePath(_ path: String) -> String {
    (path as NSString).abbreviatingWithTildeInPath
}

extension Locale {
    static let korean = Locale(identifier: "ko_KR")
}

extension Date {
    /// 예) 2026. 12. 3. 오후 3:00
    var koShort: String { formatted(Date.FormatStyle(date: .numeric, time: .shortened).locale(.korean)) }
    /// 예) 17분 전
    var koRelative: String { formatted(.relative(presentation: .named).locale(.korean)) }
}
