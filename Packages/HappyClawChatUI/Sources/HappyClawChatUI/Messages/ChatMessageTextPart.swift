import Foundation
import HappyClawCore

/// Which part of a long reply a message row draws (`HCAnswerParts`). The first part carries the
/// reply's header (status, trace, attachments); the last part shown carries its action strip and
/// file links. A part may be one line chunk of a huge code block (`part.code`).
public struct ChatMessageTextPart: Equatable {
    /// Index into the reply's parts (stable while chunks of a folded block come and go).
    public let index: Int
    public let part: HCAnswerPart
    /// The last part the reader sees: the reply's last part, or a collapsed block's first chunk
    /// when that block ends the reply.
    public let isLast: Bool

    public init(index: Int, parts: [HCAnswerPart], lastVisible: Int? = nil) {
        self.index = index
        part = parts.indices.contains(index) ? parts[index] : HCAnswerPart(text: "")
        isLast = index == (lastVisible ?? parts.count - 1)
    }

    public var text: String { part.text }
    public var isFirst: Bool { index == 0 }
}
