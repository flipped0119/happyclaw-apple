public enum HCComposerCaretSelection: Equatable, Sendable {
    case endOfText
    case caret(utf16Offset: Int)
    case rangeSelection
}

public enum HCComposerAutocompleteTrigger: Equatable, Sendable {
    case slash(query: String, range: Range<String.Index>)
    case file(query: String, range: Range<String.Index>)

    public var query: String {
        switch self {
        case let .slash(query, _), let .file(query, _): query
        }
    }

    public var range: Range<String.Index> {
        switch self {
        case let .slash(_, range), let .file(_, range): range
        }
    }

    public var dismissKey: String {
        switch self {
        case .slash: "slash:\(query)"
        case .file: "file:\(query)"
        }
    }

    public var tokenText: String {
        switch self {
        case .slash: "/" + query
        case .file: "@" + query
        }
    }

    public struct ReplacementResult: Equatable, Sendable {
        public let text: String
        public let cursorUTF16Offset: Int

        public init(text: String, cursorUTF16Offset: Int) {
            self.text = text
            self.cursorUTF16Offset = cursorUTF16Offset
        }
    }

    public static func containsTriggerCandidate(_ text: String) -> Bool {
        text.contains("/") || text.contains("@")
    }

    public static func cursorIndex(in text: String, utf16Offset: Int) -> String.Index {
        let units = text.utf16
        let offset = min(max(0, utf16Offset), units.count)
        var index = units.index(units.startIndex, offsetBy: offset)
        // UIKit offsets can split a surrogate pair or a multi-scalar Character.
        while index > units.startIndex {
            if let boundary = String.Index(index, within: text) { return boundary }
            units.formIndex(before: &index)
        }
        return text.startIndex
    }

    public static func detect(in text: String) -> HCComposerAutocompleteTrigger? {
        detect(in: text, cursor: text.endIndex)
    }

    public static func detect(in text: String, utf16Offset: Int?) -> HCComposerAutocompleteTrigger? {
        let cursor = utf16Offset.map { cursorIndex(in: text, utf16Offset: $0) } ?? text.endIndex
        return detect(in: text, cursor: cursor)
    }

    public static func detect(in text: String, selection: HCComposerCaretSelection) -> HCComposerAutocompleteTrigger? {
        switch selection {
        case .endOfText:
            return detect(in: text, cursor: text.endIndex)
        case let .caret(utf16Offset):
            return detect(in: text, cursor: cursorIndex(in: text, utf16Offset: utf16Offset))
        case .rangeSelection:
            return nil
        }
    }

    public static func detect(in text: String, cursor: String.Index) -> HCComposerAutocompleteTrigger? {
        guard !text.isEmpty, cursor >= text.startIndex, cursor <= text.endIndex else { return nil }
        let prefix = text[..<cursor]
        let tokenStart = prefix.lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
        guard tokenStart < cursor else { return nil }
        let range = tokenStart..<cursor
        let token = String(text[range])
        if token.hasPrefix("/") {
            let query = String(token.dropFirst())
            guard !query.contains("/") else { return nil }
            return .slash(query: query, range: range)
        }
        if token.hasPrefix("@") && !token.hasPrefix("@\"") {
            return .file(query: String(token.dropFirst()), range: range)
        }
        return nil
    }

    public static func applying(
        replacement: String,
        to text: String,
        selection: HCComposerCaretSelection,
        expectedDismissKey: String
    ) -> ReplacementResult? {
        guard let fresh = detect(in: text, selection: selection),
              fresh.dismissKey == expectedDismissKey else { return nil }
        return applying(replacement: replacement, to: text, range: fresh.range)
    }

    public static func applying(
        replacement: String, to text: String, range: Range<String.Index>
    ) -> ReplacementResult? {
        guard range.lowerBound >= text.startIndex, range.upperBound <= text.endIndex,
              range.lowerBound <= range.upperBound else { return nil }
        let lowerOffset = text.utf8.distance(from: text.startIndex, to: range.lowerBound)
        let upperOffset = text.utf8.distance(from: text.startIndex, to: range.upperBound)
        guard lowerOffset >= 0, upperOffset >= lowerOffset, upperOffset <= text.utf8.count else { return nil }
        let rawLower = text.utf8.index(text.startIndex, offsetBy: lowerOffset)
        let rawUpper = text.utf8.index(text.startIndex, offsetBy: upperOffset)
        guard let lower = String.Index(rawLower, within: text),
              let upper = String.Index(rawUpper, within: text),
              lower == range.lowerBound, upper == range.upperBound else { return nil }
        let safeRange = lower..<upper
        let reuseSpace = replacement.hasSuffix(" ") && safeRange.upperBound < text.endIndex && text[safeRange.upperBound] == " "
        let effectiveReplacement = reuseSpace ? String(replacement.dropLast()) : replacement
        let cursor = text[..<safeRange.lowerBound].utf16.count + effectiveReplacement.utf16.count + (reuseSpace ? 1 : 0)
        var updated = text
        updated.replaceSubrange(safeRange, with: effectiveReplacement)
        return ReplacementResult(text: updated, cursorUTF16Offset: min(cursor, updated.utf16.count))
    }
}
