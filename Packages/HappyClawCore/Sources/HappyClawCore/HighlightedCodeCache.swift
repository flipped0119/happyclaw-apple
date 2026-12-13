import CryptoKit
import Foundation
import HappyClawKit

/// A highlighted code block together with the cache key it was rendered for.
public struct HighlightedCode: Equatable, Sendable {
    public let key: String
    public let value: AttributedString

    public init(key: String, value: AttributedString) {
        self.key = key
        self.value = value
    }
}

/// Syntax-highlighted code blocks, rendered once per distinct (language, appearance, code).
///
/// A code block's view is recycled as soon as it scrolls out of a lazy stack, so a per-view cache
/// re-tokenizes and re-renders every block each time it scrolls back in, and shows it unstyled
/// until that finishes. Settled text never changes, so the rendered result is kept process-wide
/// and read synchronously on the next appearance. Cleared with the other parsed-text caches.
///
/// The cache only speeds things up: a block too large to keep is still highlighted, the view
/// holds its own result (`HighlightedCode`) and `display` falls back to it.
public enum HighlightedCodeCache {
    /// Estimated bytes an entry holds per byte of code: the rendered `AttributedString` carries the
    /// text plus a run of attributes per token, several times the size of the source.
    static let costPerCodeByte = 8
    /// About 2 MB of code in total; a single block up to about 250 KB of code is kept.
    static let memo = TextMemo<AttributedString>(capacity: 512, maxTotalCost: 16_000_000, maxEntryCost: 2_000_000)

    /// `language|appearance|SHA-256(code)|length`: the key does not hold a second copy of the code.
    public static func key(code: String, language: String, isDark: Bool) -> String {
        let data = Data(code.utf8)
        let digest = HCHex.lowercase(SHA256.hash(data: data))
        return "\(language.lowercased())|\(isDark ? "dark" : "light")|\(digest)|\(data.count)"
    }

    static func cost(ofCodeBytes count: Int) -> Int {
        count.multipliedReportingOverflow(by: costPerCodeByte).overflow ? Int.max : count * costPerCodeByte
    }

    /// The rendered block if it was rendered before; never renders.
    public static func cached(_ key: String) -> AttributedString? {
        memo.cachedValue(for: key)
    }

    /// Returns the cached block, rendering it on a miss and keeping it when it fits. Safe off the
    /// main actor. The result is returned whether or not the cache kept it.
    public static func value(for key: String, codeByteCount: Int, render: () -> AttributedString) -> AttributedString {
        memo.value(for: key, cost: cost(ofCodeBytes: codeByteCount)) {
            HCPerf.measure(.codeHighlight, render)
        }
    }

    /// Renders a block the way a code block view does off the main actor, for the view to hold.
    public static func highlight(code: String, key: String, render: () -> AttributedString) -> HighlightedCode {
        HighlightedCode(key: key, value: value(for: key, codeByteCount: code.utf8.count, render: render))
    }

    /// 纯文本分支既不查询缓存，也不构造代码摘要；启用高亮时一次求出缓存键及当前可显示的内容。
    public static func prepareDisplay(
        code: @autoclosure () -> String, language: String, isDark: Bool,
        deferHighlighting: Bool, local: HighlightedCode?
    ) -> (key: String?, shown: AttributedString?) {
        guard !deferHighlighting else { return (nil, nil) }
        let key = key(code: code(), language: language, isDark: isDark)
        return (key, display(key: key, deferHighlighting: false, local: local))
    }

    /// What a code block shows: the shared cache, else the view's own result for this key, else
    /// `nil` for plain text. Deferred highlighting (no selection, e.g. export) always shows plain text.
    public static func display(key: String, deferHighlighting: Bool, local: HighlightedCode?) -> AttributedString? {
        resolve(key: key, deferHighlighting: deferHighlighting, shared: deferHighlighting ? nil : cached(key), local: local)
    }

    /// The choice `display` makes, with the shared cache lookup passed in.
    public static func resolve(
        key: String, deferHighlighting: Bool, shared: AttributedString?, local: HighlightedCode?
    ) -> AttributedString? {
        guard !deferHighlighting else { return nil }
        if let shared { return shared }
        if let local, local.key == key { return local.value }
        return nil
    }

    public static var cachedEntryCount: Int { memo.count }
}
