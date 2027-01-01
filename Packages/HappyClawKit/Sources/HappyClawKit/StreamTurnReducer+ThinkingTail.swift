import Foundation

extension StreamTurnReducer {
    /// Maximum character budget retained in the rolling tail buffer so `thinking_delta`
    /// maintenance stays O(delta) regardless of total reasoning length.
    static let thinkingTailBufferLimit = 1_536
    static let thinkingTailBufferTrimTarget = 1_024

    public static let thinkingTailMaxLines = 3
    public static let thinkingTailMaxCharacters = 360

    /// Bounded trailing reasoning lines for live tail-preview rendering.
    /// Reads the incrementally maintained `thinkingTailText` in O(1) during live streaming,
    /// falling back to a one-off extraction only if `steps` were populated directly in tests.
    public var liveThinkingTailPreview: String {
        if !thinkingTailText.isEmpty { return thinkingTailText }
        guard hasThinkingText else { return "" }
        return Self.extractThinkingTail(from: combinedThinkingText)
    }

    mutating func appendThinkingTailDelta(_ delta: String, startingNewStep: Bool) {
        guard !delta.isEmpty else { return }
        if startingNewStep && !thinkingTailBuffer.isEmpty && !thinkingTailBuffer.hasSuffix("\n\n") {
            thinkingTailBuffer.append(thinkingTailBuffer.hasSuffix("\n") ? "\n" : "\n\n")
        }
        thinkingTailBuffer.append(delta)
        trimThinkingTailBufferIfNeeded()
        thinkingTailText = Self.extractThinkingTail(from: thinkingTailBuffer)
    }

    mutating func rebuildThinkingTailFromSteps() {
        var collected = ""
        var isLatestThinkingStep = true
        for step in steps.reversed() where step.kind == .thinking {
            guard let raw = step.text, !raw.isEmpty else { continue }
            guard let firstNonWS = raw.firstIndex(where: { !$0.isWhitespace }) else { continue }
            // Preserve trailing newlines/spaces on the latest thinking step so subsequent
            // `thinking_delta` chunks join with exact boundaries (trimming happens only when
            // formatting `thinkingTailText`).
            let slice: Substring
            if isLatestThinkingStep {
                slice = raw[firstNonWS...]
                isLatestThinkingStep = false
            } else if let lastNonWS = raw.lastIndex(where: { !$0.isWhitespace }) {
                slice = raw[firstNonWS...lastNonWS]
            } else {
                continue
            }
            if collected.isEmpty {
                collected = String(slice.suffix(Self.thinkingTailBufferLimit))
            } else {
                let remaining = Self.thinkingTailBufferLimit - collected.count - 2
                guard remaining > 0 else { break }
                collected = String(slice.suffix(remaining)) + "\n\n" + collected
            }
            if collected.count >= Self.thinkingTailBufferLimit { break }
        }
        thinkingTailBuffer = collected
        thinkingTailText = Self.extractThinkingTail(from: thinkingTailBuffer)
    }

    private mutating func trimThinkingTailBufferIfNeeded() {
        guard thinkingTailBuffer.count > Self.thinkingTailBufferLimit else { return }
        let dropCount = thinkingTailBuffer.count - Self.thinkingTailBufferTrimTarget
        if let cut = thinkingTailBuffer.index(
            thinkingTailBuffer.startIndex,
            offsetBy: dropCount,
            limitedBy: thinkingTailBuffer.endIndex
        ) {
            thinkingTailBuffer = String(thinkingTailBuffer[cut...])
        }
    }

    /// Extracts the trailing `maxLines` non-empty lines (bounded to `maxCharacters`) by scanning
    /// backwards in O(tail) time.
    public static func extractThinkingTail(
        from fullText: String,
        maxLines: Int = thinkingTailMaxLines,
        maxCharacters: Int = thinkingTailMaxCharacters
    ) -> String {
        guard maxLines > 0, maxCharacters > 0, !fullText.isEmpty else { return "" }

        var collected: [String] = []
        collected.reserveCapacity(maxLines)
        var collectedChars = 0
        var lineEnd = fullText.endIndex

        while lineEnd > fullText.startIndex, collected.count < maxLines, collectedChars < maxCharacters {
            while lineEnd > fullText.startIndex {
                let prev = fullText.index(before: lineEnd)
                if fullText[prev].isNewline {
                    lineEnd = prev
                } else {
                    break
                }
            }
            guard lineEnd > fullText.startIndex else { break }

            var lineStart = lineEnd
            var scanned = 0
            let maxLineScan = maxCharacters + 64
            while lineStart > fullText.startIndex, scanned < maxLineScan {
                let prev = fullText.index(before: lineStart)
                if fullText[prev].isNewline { break }
                lineStart = prev
                scanned += 1
            }

            let trimmed = fullText[lineStart ..< lineEnd].trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                let remainingBudget = maxCharacters - collectedChars - (collected.isEmpty ? 0 : 1)
                if remainingBudget <= 0 { break }
                let piece = trimmed.count <= remainingBudget ? trimmed : String(trimmed.suffix(remainingBudget))
                collected.append(piece)
                collectedChars += piece.count + (collected.count > 1 ? 1 : 0)
            }
            lineEnd = lineStart
            if scanned >= maxLineScan { break }
        }

        guard !collected.isEmpty else { return "" }
        return collected.reversed().joined(separator: "\n")
    }
}
