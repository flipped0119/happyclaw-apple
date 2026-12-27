import Foundation
import HappyClawKit

public enum HCWorkItemReportCardPolicy {
    public static let foldCharacterThreshold = 600
    public static let foldLineThreshold = 10
    public static let statePartKey = "workItemReport"

    public enum ReportState: String, Sendable, Equatable, CaseIterable {
        case ready, blocked, failed

        public var badgeText: String {
            switch self {
            case .ready: "已完成"
            case .blocked: "阻塞"
            case .failed: "失败"
            }
        }
    }

    public struct Metadata: Sendable, Equatable {
        public let itemLabel: String?
        public let title: String?
        public let state: ReportState?

        public init(itemLabel: String? = nil, title: String? = nil, state: ReportState? = nil) {
            self.itemLabel = itemLabel
            self.title = title
            self.state = state
        }
    }

    public struct ParsedReport: Sendable, Equatable {
        public let metadata: Metadata?
        public let body: String
        public let isFoldable: Bool
        public let foldedPreview: String

        public init(metadata: Metadata?, body: String, isFoldable: Bool, foldedPreview: String) {
            self.metadata = metadata
            self.body = body
            self.isFoldable = isFoldable
            self.foldedPreview = foldedPreview
        }
    }

    public static func parse(_ content: String) -> ParsedReport {
        let (metadata, body) = extractMetadataAndBody(from: content)
        let foldable = shouldFold(content: body)
        let preview = foldable ? foldedPreview(for: body) : body
        return ParsedReport(metadata: metadata, body: body, isFoldable: foldable, foldedPreview: preview)
    }

    private static func isLineBreak(_ ch: Character) -> Bool {
        ch == "\n" || ch == "\r\n" || ch == "\r"
    }

    public static func shouldFold(content: String) -> Bool {
        var lines = 1
        var characters = 0
        for ch in content {
            characters += 1
            if isLineBreak(ch) { lines += 1 }
            if characters > foldCharacterThreshold || lines > foldLineThreshold { return true }
        }
        return false
    }

    public static func extractMetadataAndBody(from content: String) -> (metadata: Metadata?, body: String) {
        var rest = content.drop { $0 == " " || $0 == "\t" || isLineBreak($0) }
        let prefix = "<work_report"
        guard rest.hasPrefix(prefix) else { return (nil, content) }
        rest.removeFirst(prefix.count)

        // Consume complete quoted attributes so a '>' in a title can't end the tag.
        var attributes: [String: String] = [:]
        while true {
            let separated = rest.first?.isWhitespace == true
            rest = rest.drop(while: { $0.isWhitespace })
            if rest.hasPrefix("/>") {
                rest.removeFirst(2)
                break
            }
            if rest.first == ">" {
                rest.removeFirst()
                break
            }
            guard separated, let first = rest.first, first.isLetter || first == "_" else {
                return (nil, content)
            }
            let name = rest.prefix { $0.isLetter || $0.isNumber || "_-.:".contains($0) }
            let key = String(name)
            guard attributes[key] == nil else { return (nil, content) }
            rest = rest[name.endIndex...].drop(while: { $0.isWhitespace })
            guard rest.first == "=" else { return (nil, content) }
            rest = rest.dropFirst().drop(while: { $0.isWhitespace })
            guard let quote = rest.first, quote == "\"" || quote == "'" else { return (nil, content) }
            rest.removeFirst()
            guard let end = rest.firstIndex(of: quote) else { return (nil, content) }
            attributes[key] = rest[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            rest = rest[end...].dropFirst()
        }

        rest = rest.drop { $0 == " " || $0 == "\t" }
        guard rest.isEmpty || rest.first.map(isLineBreak) == true else { return (nil, content) }
        rest = rest.drop(while: isLineBreak)

        func value(_ key: String) -> String? {
            guard let text = attributes[key], !text.isEmpty else { return nil }
            return text
        }
        let title = value("title")?
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
        let state = value("state").flatMap { ReportState(rawValue: $0.lowercased()) }
        return (Metadata(itemLabel: value("item"), title: title, state: state), String(rest))
    }

    public static func foldedPreview(for body: String) -> String {
        guard shouldFold(content: body) else { return body }
        var end = body.startIndex
        var lines = 1
        var characters = 0
        var boundary: (index: String.Index, offset: Int)?
        while end < body.endIndex && characters < foldCharacterThreshold {
            let ch = body[end]
            if isLineBreak(ch) {
                if lines == foldLineThreshold { break }
                lines += 1
            }
            if ch.isWhitespace { boundary = (end, characters) }
            characters += 1
            body.formIndex(after: &end)
        }
        // Avoid splitting a word if the previous break costs at most 32 characters.
        if end < body.endIndex, !body[end].isWhitespace, let boundary,
           characters - boundary.offset <= 32 {
            end = boundary.index
        }
        while end > body.startIndex && body[body.index(before: end)].isWhitespace {
            body.formIndex(before: &end)
        }
        let slice = body[..<end]
        // Scan only the retained lines, since backing up to a word boundary can drop a fence.
        var fence: HCAnswerParts.Fence?
        for line in slice.split(whereSeparator: isLineBreak) {
            let indent = line.prefix(while: { $0 == " " })
            guard indent.count <= 3 else { continue }
            let trimmed = String(line[indent.endIndex...])
            if let open = fence {
                if open.isClosed(by: trimmed) { fence = nil }
            } else {
                fence = HCAnswerParts.Fence.opening(trimmed)
            }
        }
        guard let fence else { return String(slice) }
        return String(slice) + "\n" + String(repeating: String(fence.marker), count: fence.length)
    }

    public static func quoteAuthorLabel(for message: ChatMessage) -> String {
        if message.isWorkItemInputReport {
            let sender = message.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
            return sender.isEmpty ? "后台任务" : sender
        }
        return message.isFromMe ? "助手" : "我"
    }

    public static func quoteBannerTitle(for message: ChatMessage) -> String {
        if message.isWorkItemInputReport {
            return "引用\(quoteAuthorLabel(for: message))回报"
        }
        return message.isFromMe ? "引用助手回复" : "引用我的消息"
    }

    public static func formatQuotedMessage(_ quotedReply: ChatMessage, replyText: String) -> String {
        let sourceContent: String
        if quotedReply.isWorkItemInputReport {
            let body = extractMetadataAndBody(from: quotedReply.content).body
            sourceContent = body.contains { !$0.isWhitespace } ? body : quotedReply.content
        } else {
            sourceContent = quotedReply.content
        }
        let excerpt = sourceContent
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = excerpt.count > 160 ? String(excerpt.prefix(160)) + "…" : excerpt
        let author = quoteAuthorLabel(for: quotedReply)
        return replyText.isEmpty
            ? "> **\(author)**：\(clipped)"
            : "> **\(author)**：\(clipped)\n\n\(replyText)"
    }
}
