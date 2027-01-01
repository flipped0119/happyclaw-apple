import Foundation
import HappyClawKit

/// Strips redundant auto-generated `[图片]`, `[图片: <name/path>]`, and `[图片：<name/path>]`
/// placeholders from messages that already carry image attachments.
///
/// Strictly preserves error/status placeholders (such as `[图片下载失败...]`, `[图片过大...]`,
/// `[图片（保存失败）]`, `[图片消息（...）]`), valid Markdown links/references, fenced code
/// blocks (matched by fence character and length), mid-sentence mentions, and every message
/// without image attachments.
public enum HCMessageImagePlaceholderStripper: Sendable {
    /// Canonical display body for a `ChatMessage`, computed on the full Markdown before splitting.
    public nonisolated static func displayContent(for message: ChatMessage) -> String {
        let hasImageAttachments = message.attachments?.contains(where: \.isImage) == true
        return stripLeadingImagePlaceholders(
            from: message.content,
            hasImageAttachments: hasImageAttachments
        )
    }

    public nonisolated static func stripLeadingImagePlaceholders(
        from text: String,
        hasImageAttachments: Bool
    ) -> String {
        guard hasImageAttachments, !text.isEmpty, text.contains("[图片") else {
            return text
        }

        let lines = splitPreservingLineEndings(text)
        var kept: [(content: Substring, ending: Substring, wasBlank: Bool)] = []
        var didStrip = false
        var inLeadingSection = true
        var activeFence: HCAnswerParts.Fence?
        var droppedSinceLastKeptContent = false

        for line in lines {
            let content = line.content
            let trimmed = trimHorizontalWhitespace(content)

            if trimmed.isEmpty {
                if inLeadingSection && didStrip {
                    // Drop blank lines immediately following stripped leading placeholders.
                    continue
                }
                if !inLeadingSection && activeFence == nil && droppedSinceLastKeptContent {
                    // Avoid leaving duplicate blank lines right after a stripped standalone placeholder line.
                    if kept.last?.wasBlank == true {
                        continue
                    }
                }
                kept.append((content, line.ending, true))
                continue
            }

            if inLeadingSection {
                let (strippedCount, remainder) = consumeLeadingPlaceholders(in: trimmed)
                if strippedCount > 0 {
                    didStrip = true
                    // Drop any blank lines that only preceded these stripped leading placeholders.
                    while kept.last?.wasBlank == true {
                        kept.removeLast()
                    }
                    if remainder.isEmpty {
                        continue
                    }
                    // Leading inline placeholder(s) followed by real text on the same line.
                    inLeadingSection = false
                    droppedSinceLastKeptContent = false
                    if let fence = HCAnswerParts.Fence.opening(remainder) {
                        activeFence = fence
                    }
                    kept.append((remainder, line.ending, false))
                    continue
                }
                inLeadingSection = false
            }

            if let fence = activeFence {
                if fence.isClosed(by: trimmed) {
                    activeFence = nil
                }
                droppedSinceLastKeptContent = false
                kept.append((content, line.ending, false))
                continue
            }

            if let fence = HCAnswerParts.Fence.opening(trimmed) {
                activeFence = fence
                droppedSinceLastKeptContent = false
                kept.append((content, line.ending, false))
                continue
            }

            let (strippedCount, remainder) = consumeLeadingPlaceholders(in: trimmed)
            if strippedCount > 0 && remainder.isEmpty {
                didStrip = true
                droppedSinceLastKeptContent = true
                continue
            }

            droppedSinceLastKeptContent = false
            kept.append((content, line.ending, false))
        }

        guard didStrip else { return text }

        // Trim leading blank lines exposed by stripping.
        var start = 0
        while start < kept.count && kept[start].wasBlank {
            start += 1
        }
        // Trim trailing blank lines exposed by stripping trailing standalone placeholders.
        var end = kept.count
        if droppedSinceLastKeptContent {
            while end > start && kept[end - 1].wasBlank {
                end -= 1
            }
        } else {
            while end > start && kept[end - 1].wasBlank && kept[end - 1].ending.isEmpty {
                end -= 1
            }
        }

        guard start < end else { return "" }

        var result = ""
        result.reserveCapacity(text.count)
        for index in start..<end {
            result.append(contentsOf: kept[index].content)
            if index < end - 1 {
                result.append(contentsOf: kept[index].ending)
            } else if !droppedSinceLastKeptContent && !kept[index].ending.isEmpty {
                // Keep original trailing newline only when no trailing placeholder was stripped.
                // (Wait: if the final line wasn't followed by a stripped line, keep only if text didn't end cleanly.)
            }
        }

        return result.contains(where: { !$0.isWhitespace }) ? result : ""
    }

    private nonisolated static func splitPreservingLineEndings(
        _ text: String
    ) -> [(content: Substring, ending: Substring)] {
        var result: [(Substring, Substring)] = []
        var lineStart = text.startIndex
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\r\n" || ch == "\n" || ch == "\r" {
                let nextIdx = text.index(after: idx)
                result.append((text[lineStart..<idx], text[idx..<nextIdx]))
                lineStart = nextIdx
                idx = nextIdx
            } else {
                idx = text.index(after: idx)
            }
        }
        if lineStart < text.endIndex {
            result.append((text[lineStart..<text.endIndex], text[text.endIndex..<text.endIndex]))
        }
        return result
    }

    private nonisolated static func trimHorizontalWhitespace(_ s: Substring) -> Substring {
        var start = s.startIndex
        while start < s.endIndex && isHorizontalWhitespace(s[start]) {
            start = s.index(after: start)
        }
        var end = s.endIndex
        while end > start {
            let prev = s.index(before: end)
            if isHorizontalWhitespace(s[prev]) {
                end = prev
            } else {
                break
            }
        }
        return s[start..<end]
    }

    private nonisolated static func isHorizontalWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\u{00A0}" || ch == "\u{3000}"
    }

    /// Consumes one or more consecutive valid image placeholder tokens from the start of `line`,
    /// separated by horizontal whitespace. Returns the count consumed and the trimmed remainder.
    private nonisolated static func consumeLeadingPlaceholders(
        in line: Substring
    ) -> (count: Int, remainder: Substring) {
        var cursor = line.startIndex
        var count = 0

        while cursor < line.endIndex {
            let slice = line[cursor...]
            guard let endOfToken = matchSinglePlaceholderPrefix(in: slice) else {
                break
            }
            count += 1
            cursor = endOfToken
            while cursor < line.endIndex && isHorizontalWhitespace(line[cursor]) {
                cursor = line.index(after: cursor)
            }
        }

        return (count, line[cursor...])
    }

    /// Matches a single valid `[图片]`, `[图片: <non-empty>]`, or `[图片：<non-empty>]` token at
    /// the start of `slice`, supporting balanced inner brackets such as `[图片: shot [v2].png]`.
    /// Rejects valid Markdown link syntax (`[label](dest)`, `[label][ref]`, `[label][]`, `[label]: url`).
    /// Returns the index immediately after the closing `]`, or `nil` if invalid.
    private nonisolated static func matchSinglePlaceholderPrefix(
        in slice: Substring
    ) -> Substring.Index? {
        guard slice.first == "[" else { return nil }
        let contentStart = slice.index(after: slice.startIndex)
        var idx = contentStart
        var depth = 0
        var closingBracket: Substring.Index?

        while idx < slice.endIndex {
            let ch = slice[idx]
            if ch == "\n" || ch == "\r" || ch == "\r\n" {
                return nil
            }
            if ch == "[" {
                depth += 1
            } else if ch == "]" {
                if depth == 0 {
                    closingBracket = idx
                    break
                }
                depth -= 1
            }
            idx = slice.index(after: idx)
        }

        guard let closeIdx = closingBracket else { return nil }
        let inner = trimHorizontalWhitespace(slice[contentStart..<closeIdx])
        guard isValidImagePlaceholderInner(inner) else { return nil }
        let afterClose = slice.index(after: closeIdx)
        guard !hasMarkdownLinkSuffix(at: afterClose, in: slice) else { return nil }
        return afterClose
    }

    /// Returns `true` when `]` is immediately followed by a Markdown inline link target `(...)`,
    /// reference-style link label `[...]` / `[]`, or link reference definition `:`.
    private nonisolated static func hasMarkdownLinkSuffix(
        at index: Substring.Index,
        in slice: Substring
    ) -> Bool {
        guard index < slice.endIndex else { return false }
        let next = slice[index]
        return next == "(" || next == "[" || next == ":"
    }

    /// Validates the trimmed interior of `[...]` as either `图片` or `图片:<non-empty>` / `图片：<non-empty>`.
    /// Rejects error/status notices like `图片下载失败...`, `图片过大...`, `图片（保存失败）`, `图片消息（...）`.
    private nonisolated static func isValidImagePlaceholderInner(_ inner: Substring) -> Bool {
        guard inner.hasPrefix("图片") else { return false }
        let afterKeyword = inner.dropFirst(2)
        if afterKeyword.isEmpty {
            return true
        }
        let afterSpaces = afterKeyword.drop(while: isHorizontalWhitespace)
        guard let first = afterSpaces.first, first == ":" || first == "：" else {
            return false
        }
        let payload = trimHorizontalWhitespace(afterSpaces.dropFirst())
        return !payload.isEmpty
    }
}
