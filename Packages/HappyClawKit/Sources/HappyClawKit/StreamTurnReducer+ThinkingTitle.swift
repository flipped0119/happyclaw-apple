import Foundation

extension StreamTurnReducer {
    /// Upper bound on how many characters of the first non-empty line `extractThinkingTitle` inspects.
    /// Avoids O(n²) scans when a reasoning burst emits thousands of characters before its first newline.
    private static let thinkingTitleScanLimit = 256

    /// Scans at most `thinkingTitleScanLimit` characters past leading whitespace/empty lines to find
    /// the first non-empty title line without ever scanning the tail of a long single-line burst.
    private static func scanThinkingTitleLine(in text: String) -> (cleaned: String, isFinalized: Bool)? {
        var idx = text.startIndex
        var totalScanned = 0
        let maxTotalScan = thinkingTitleScanLimit * 4

        while idx < text.endIndex && totalScanned < maxTotalScan {
            // Skip leading whitespace and blank lines.
            while idx < text.endIndex && totalScanned < maxTotalScan && text[idx].isWhitespace {
                idx = text.index(after: idx)
                totalScanned += 1
            }
            guard idx < text.endIndex && totalScanned < maxTotalScan else { return nil }

            let lineStart = idx
            var lineScanned = 0
            var hitNewline = false
            while idx < text.endIndex && lineScanned < thinkingTitleScanLimit && totalScanned < maxTotalScan {
                if text[idx].isNewline {
                    hitNewline = true
                    break
                }
                idx = text.index(after: idx)
                lineScanned += 1
                totalScanned += 1
            }
            let lineEnd = idx
            if hitNewline {
                idx = text.index(after: idx)
                totalScanned += 1
            }

            let cleaned = text[lineStart..<lineEnd]
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "#", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                let finalized = hitNewline || lineScanned >= thinkingTitleScanLimit
                return (cleaned, finalized)
            }
            // If this line was only markers (`**` / `#`) without a newline, wait for more deltas unless capped.
            if !hitNewline {
                return nil
            }
        }
        return nil
    }

    /// True once the first non-empty title line is complete (terminated by a newline or reaching
    /// `thinkingTitleScanLimit`), so later `thinking_delta` chunks cannot change the extracted title.
    static func hasFinalizedThinkingTitle(in text: String) -> Bool {
        scanThinkingTitleLine(in: text)?.isFinalized ?? false
    }

    public static func extractThinkingTitle(from text: String) -> String? {
        guard let cleaned = scanThinkingTitleLine(in: text)?.cleaned, !cleaned.isEmpty else {
            return nil
        }
        return cleaned.count > 60 ? String(cleaned.prefix(59)) + "…" : cleaned
    }
}
