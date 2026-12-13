import Foundation

/// Which part of a long reply a message row draws (`HCAnswerParts`). The first part carries the
/// reply's header (status, trace, attachments); the last carries its action strip and file links.
struct ChatMessageTextPart: Equatable {
    let index: Int
    let count: Int
    let text: String

    init(index: Int, texts: [String]) {
        self.index = index
        count = texts.count
        text = texts.indices.contains(index) ? texts[index] : ""
    }

    var isFirst: Bool { index == 0 }
    var isLast: Bool { index == count - 1 }
}
