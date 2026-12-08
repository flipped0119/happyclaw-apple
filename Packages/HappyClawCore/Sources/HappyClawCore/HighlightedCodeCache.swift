import Foundation

/// Syntax-highlighted code blocks, rendered once per distinct (language, appearance, code).
///
/// A code block's view is recycled as soon as it scrolls out of a lazy stack, so a per-view cache
/// re-tokenizes and re-renders every block each time it scrolls back in, and shows it unstyled
/// until that finishes. Settled text never changes, so the rendered result is kept process-wide
/// and read synchronously on the next appearance. Cleared with the other parsed-text caches.
public enum HighlightedCodeCache {
    static let memo = TextMemo<AttributedString>(capacity: 512, maxTotalCost: 4_000_000, maxEntryCost: 17_000)

    public static func key(code: String, language: String, isDark: Bool) -> String {
        "\(language.lowercased())|\(isDark ? "dark" : "light")|\(code)"
    }

    /// The rendered block if it was rendered before; never renders.
    public static func cached(_ key: String) -> AttributedString? {
        memo.cachedValue(for: key)
    }

    /// Returns the cached block, rendering and keeping it on a miss. Safe off the main actor.
    public static func value(for key: String, render: () -> AttributedString) -> AttributedString {
        memo.value(for: key, build: render)
    }

    public static var cachedEntryCount: Int { memo.count }
}
