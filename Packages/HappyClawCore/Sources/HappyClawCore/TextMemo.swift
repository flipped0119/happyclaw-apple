import Foundation

/// Bounded, thread-safe LRU memoization for immutable text parsing results.
///
/// Chat rows re-parse their content whenever they scroll back into view, so the cache must hold
/// at least a long session's worth of messages; 24 FIFO entries made a 200+ message session
/// re-parse Markdown on almost every row that re-appeared while scrolling.
final class TextMemo<Value: Sendable>: @unchecked Sendable {
    private struct Entry {
        let value: Value
        let cost: Int
        var lastUse: UInt64
    }

    private let lock = NSLock()
    private let capacity: Int
    private let maxTotalCost: Int
    private let maxEntryCost: Int
    private var entries: [String: Entry] = [:]
    private var totalCost = 0
    private var clock: UInt64 = 0

    /// - Parameters:
    ///   - capacity: maximum number of cached sources.
    ///   - maxTotalCost: bound on the summed UTF-8 size of cached sources.
    ///   - maxEntryCost: sources larger than this are computed but never retained.
    init(capacity: Int = 512, maxTotalCost: Int = 8_000_000, maxEntryCost: Int = 256_000) {
        self.capacity = max(1, capacity)
        self.maxTotalCost = max(1, maxTotalCost)
        self.maxEntryCost = max(0, maxEntryCost)
    }

    func value(for source: String, build: () -> Value) -> Value {
        lock.lock()
        clock &+= 1
        if var entry = entries[source] {
            entry.lastUse = clock
            entries[source] = entry
            lock.unlock()
            return entry.value
        }
        lock.unlock()

        // Build outside the lock so concurrent callers parsing other text are not serialized.
        let value = build()
        let cost = source.utf8.count
        guard cost <= maxEntryCost else { return value }

        lock.lock(); defer { lock.unlock() }
        clock &+= 1
        if let existing = entries[source] { return existing.value }
        if entries.count >= capacity || totalCost + cost > maxTotalCost {
            evictLeastRecentlyUsed(makingRoomFor: cost)
        }
        entries[source] = Entry(value: value, cost: cost, lastUse: clock)
        totalCost += cost
        return value
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
        totalCost = 0
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }

    /// Evicts least recently used entries until the new one fits, and at least a tenth of the
    /// capacity at once: one ordered pass per batch instead of a full scan per insert once full.
    private func evictLeastRecentlyUsed(makingRoomFor cost: Int) {
        let batch = max(1, capacity / 10)
        var removed = 0
        for (key, entry) in entries.sorted(by: { $0.value.lastUse < $1.value.lastUse }) {
            let fits = entries.count < capacity && totalCost + cost <= maxTotalCost
            if fits && removed >= batch { break }
            entries.removeValue(forKey: key)
            totalCost -= entry.cost
            removed += 1
        }
    }
}

/// Inline Markdown (`**bold**`, `` `code` ``, links) parsed once per distinct text.
public enum InlineMarkdown {
    static let cache = TextMemo<AttributedString?>(capacity: 2_048, maxTotalCost: 4_000_000, maxEntryCost: 32_000)

    /// `nil` when Foundation cannot parse the text; callers render it as plain text.
    public static func attributed(_ raw: String) -> AttributedString? {
        cache.value(for: raw) {
            try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        }
    }
}

/// The process-wide parsed-text caches hold message text: clear them on sign-out or account switch.
public enum ParsedTextCaches {
    public static func removeAll() {
        InlineMarkdown.cache.removeAll()
        MarkdownReader.parsed.removeAll()
        WorkspacePath.referenceCache.removeAll()
        LightweightSyntax.tokenCache.removeAll()
    }
}
