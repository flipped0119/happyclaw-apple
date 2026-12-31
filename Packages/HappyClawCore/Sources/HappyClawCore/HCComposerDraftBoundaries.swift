import Foundation

/// Quantized O(1) draft boundary flags derived from raw composer text.
///
/// Outer composer views observe only this value instead of raw `composerText` so ordinary typing
/// (`"a"` -> `"ab"` -> `"abc"`) produces zero outer SwiftUI body invalidations after the initial
/// empty -> non-empty transition.
public struct HCComposerDraftBoundaries: Equatable, Sendable {
    public static let pageOfferMinimumLines = 4
    public static let pageOfferMinimumCharacters = 160

    public var isEmpty: Bool
    public var hasSlashPrefix: Bool
    public var hasMentionTrigger: Bool
    public var offersPageEditor: Bool

    public static let empty = HCComposerDraftBoundaries(
        isEmpty: true,
        hasSlashPrefix: false,
        hasMentionTrigger: false,
        offersPageEditor: false
    )

    public init(
        isEmpty: Bool,
        hasSlashPrefix: Bool,
        hasMentionTrigger: Bool,
        offersPageEditor: Bool
    ) {
        self.isEmpty = isEmpty
        self.hasSlashPrefix = hasSlashPrefix
        self.hasMentionTrigger = hasMentionTrigger
        self.offersPageEditor = offersPageEditor
    }

    public var hasAutocompleteCandidate: Bool {
        hasSlashPrefix || hasMentionTrigger
    }

    /// Evaluates quantized boundary flags in a single linear pass with early exits where safe.
    public static func evaluate(_ text: String) -> HCComposerDraftBoundaries {
        if text.isEmpty { return .empty }

        var isEmpty = true
        var hasSlashPrefix = false
        var hasMentionTrigger = false
        var lines = 1
        var charCount = 0
        var offersPage = false
        var previousWasWhitespace = true

        for ch in text {
            charCount += 1
            if isEmpty && !ch.isWhitespace {
                isEmpty = false
            }
            if previousWasWhitespace {
                if ch == "/" {
                    hasSlashPrefix = true
                } else if ch == "@" {
                    hasMentionTrigger = true
                }
            }
            if ch.isNewline {
                lines += 1
                if lines >= pageOfferMinimumLines {
                    offersPage = true
                }
            }
            if charCount >= pageOfferMinimumCharacters {
                offersPage = true
            }
            previousWasWhitespace = ch.isWhitespace

            // Once all four boolean states have flipped to their terminal values, stop scanning.
            if !isEmpty && hasSlashPrefix && hasMentionTrigger && offersPage {
                break
            }
        }

        return HCComposerDraftBoundaries(
            isEmpty: isEmpty,
            hasSlashPrefix: hasSlashPrefix,
            hasMentionTrigger: hasMentionTrigger,
            offersPageEditor: offersPage
        )
    }
}
