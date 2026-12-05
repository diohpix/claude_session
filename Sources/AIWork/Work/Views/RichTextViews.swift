import SwiftUI

/// 대화 메시지 목록을 TextKit 2 텍스트 뷰로 그린다 (표 · 코드 블록 지원, 크기 조절이 부드러움).
struct MessagesView: View {
    let messages: [ChatMessage]
    var assistantName = "Claude"
    @State private var document: TranscriptDocument?

    var body: some View {
        Group {
            if let document {
                TranscriptTextView(document: document)
            } else {
                Color.clear
            }
        }
        .task(id: messages) {
            let messages = messages, name = assistantName
            let built = await Task.detached(priority: .userInitiated) {
                TranscriptDocument(messages: messages, assistantName: name)
            }.value
            guard !Task.isCancelled else { return }
            document = built
        }
    }
}

/// 마크다운 문서 하나를 그린다 (원문 보기).
struct MarkdownDocumentView: View {
    let markdown: String
    @State private var document: TranscriptDocument?

    var body: some View {
        Group {
            if let document {
                TranscriptTextView(document: document)
            } else {
                Color.clear
            }
        }
        .task(id: markdown) {
            let markdown = markdown
            let built = await Task.detached(priority: .userInitiated) { TranscriptDocument(markdown: markdown) }.value
            guard !Task.isCancelled else { return }
            document = built
        }
    }
}
