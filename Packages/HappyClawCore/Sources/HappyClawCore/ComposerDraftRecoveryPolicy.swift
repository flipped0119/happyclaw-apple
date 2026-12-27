import Foundation
import HappyClawKit

/// Pure merge policy for returning failed, retried, or cancelled outgoing messages back into
/// the target session's persisted composer draft (Alma PM-560 parity).
///
/// Design invariants:
/// - Always prepends the recovered message IN FRONT of any newer draft text the user has already
///   started typing, because the failed message was written first.
/// - Idempotent: repeated recovery of the same message never duplicates it into two copies.
/// - Preserves attachments and quote metadata without silently dropping either the recovered
///   message's metadata or the user's newer draft metadata.
public enum HCComposerDraftRecoveryPolicy {
    public struct QuoteMergeResult: Equatable, Sendable {
        public let activeQuote: ChatMessage?
        /// Non-nil when the session already holds a different active quote, so the recovered
        /// quote should be preserved inline in the prepended text instead of being dropped.
        public let inlineRecoveredQuote: ChatMessage?

        public init(activeQuote: ChatMessage?, inlineRecoveredQuote: ChatMessage?) {
            self.activeQuote = activeQuote
            self.inlineRecoveredQuote = inlineRecoveredQuote
        }
    }

    /// Formats `text` with an inline Markdown blockquote prefix matching HappyClaw's outgoing quote wire format.
    public static func formatQuotedText(_ text: String, quote: ChatMessage) -> String {
        let excerpt = quote.content
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = excerpt.count > 160 ? String(excerpt.prefix(160)) + "…" : excerpt
        let author = quote.isFromMe ? "助手" : "我"
        let prefix = "> **\(author)**：\(clipped)"
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedText.isEmpty {
            return prefix
        }
        if trimmedText.hasPrefix(prefix) {
            return trimmedText
        }
        return "\(prefix)\n\n\(trimmedText)"
    }

    /// Decides how to preserve both `recovered` and `existing` reply quotes without loss.
    public static func mergeQuote(recovered: ChatMessage?, existing: ChatMessage?) -> QuoteMergeResult {
        guard let recovered else {
            return QuoteMergeResult(activeQuote: existing, inlineRecoveredQuote: nil)
        }
        guard let existing else {
            return QuoteMergeResult(activeQuote: recovered, inlineRecoveredQuote: nil)
        }
        if existing.id == recovered.id {
            return QuoteMergeResult(activeQuote: existing, inlineRecoveredQuote: nil)
        }
        return QuoteMergeResult(activeQuote: existing, inlineRecoveredQuote: recovered)
    }

    /// Resolves the recoverable text for a pending/failed message, folding `inlineQuote` when a
    /// different quote is already active in the target session's composer.
    /// When `draftText` is non-nil (including `""` for image-only drafts), it is used verbatim
    /// instead of falling back to wire-formatted `content`.
    public static func recoverableText(
        draftText: String?,
        content: String,
        inlineQuote: ChatMessage? = nil
    ) -> String {
        let base = draftText ?? content
        if let inlineQuote {
            return formatQuotedText(base, quote: inlineQuote)
        }
        return base
    }

    /// Prepends `recovered` in front of `existing` (separated by a blank line) while remaining
    /// idempotent when the same text was already prepended or equals the existing draft.
    public static func prependRecoveredText(_ recovered: String, toExistingDraft existing: String) -> String {
        let recoveredTrimmed = recovered.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recoveredTrimmed.isEmpty else { return existing }

        let existingTrimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !existingTrimmed.isEmpty else { return recovered }

        if existingTrimmed == recoveredTrimmed {
            return existing
        }
        if existingTrimmed.hasPrefix(recoveredTrimmed),
           let boundary = existingTrimmed.index(
               existingTrimmed.startIndex,
               offsetBy: recoveredTrimmed.count,
               limitedBy: existingTrimmed.endIndex
           ),
           let firstChar = existingTrimmed[boundary...].first,
           firstChar.isNewline {
            return existing
        }

        let leadingNewlinesTrimmed = existing.drop(while: { $0.isNewline })
        return "\(recoveredTrimmed)\n\n\(leadingNewlinesTrimmed)"
    }

    /// Merges `recovered` attachments with `existing` attachments without duplicates, preserving
    /// `existing` order and capping at `maxCount`.
    public static func mergeAttachments<T>(
        existing: [T],
        recovered: [T],
        id: (T) -> String,
        maxCount: Int = 10
    ) -> [T] {
        guard maxCount > 0 else { return [] }
        var seen = Set<String>()
        var result: [T] = []
        result.reserveCapacity(min(maxCount, existing.count + recovered.count))
        for item in existing {
            guard result.count < maxCount else { break }
            if seen.insert(id(item)).inserted {
                result.append(item)
            }
        }
        for item in recovered {
            guard result.count < maxCount else { break }
            if seen.insert(id(item)).inserted {
                result.append(item)
            }
        }
        return result
    }
}
