import SwiftUI
import XCTest
@testable import HappyClawCore

final class HighlightedCodeCacheTests: XCTestCase {
    override func setUp() {
        super.setUp()
        HighlightedCodeCache.memo.removeAll()
    }

    func testCachedValueReadsWithoutBuilding() {
        let memo = TextMemo<Int>(capacity: 4)
        XCTAssertNil(memo.cachedValue(for: "a"))
        XCTAssertEqual(memo.count, 0)
        _ = memo.value(for: "a") { 7 }
        XCTAssertEqual(memo.cachedValue(for: "a"), 7)
    }

    func testCachedValueCountsAsRecentUse() {
        let memo = TextMemo<String>(capacity: 2)
        _ = memo.value(for: "a") { "A" }
        _ = memo.value(for: "b") { "B" }
        XCTAssertEqual(memo.cachedValue(for: "a"), "A") // b is now least recent
        _ = memo.value(for: "c") { "C" }
        XCTAssertEqual(memo.cachedValue(for: "a"), "A")
        XCTAssertNil(memo.cachedValue(for: "b"))
    }

    func testKeySeparatesLanguageAndAppearance() {
        let swiftDark = HighlightedCodeCache.key(code: "let x = 1", language: "Swift", isDark: true)
        XCTAssertEqual(swiftDark, HighlightedCodeCache.key(code: "let x = 1", language: "swift", isDark: true))
        XCTAssertNotEqual(swiftDark, HighlightedCodeCache.key(code: "let x = 1", language: "swift", isDark: false))
        XCTAssertNotEqual(swiftDark, HighlightedCodeCache.key(code: "let x = 1", language: "python", isDark: true))
        XCTAssertNotEqual(swiftDark, HighlightedCodeCache.key(code: "let x = 2", language: "swift", isDark: true))
    }

    func testKeyHoldsDigestAndLengthNotTheCode() {
        let code = String(repeating: "x", count: 40_000)
        let key = HighlightedCodeCache.key(code: code, language: "swift", isDark: false)
        XCTAssertFalse(key.contains(code))
        XCTAssertTrue(key.hasSuffix("|40000"))
        XCTAssertLessThan(key.utf8.count, 100)
    }

    func testDeferredDisplaySkipsKeyUntilHighlightingIsEnabled() {
        let code = "let value = 42 // deferred display fixture"
        let key = HighlightedCodeCache.key(code: code, language: "swift", isDark: false)
        var localText = AttributedString(code)
        localText.foregroundColor = .purple
        let local = HighlightedCode(key: key, value: localText)
        var sourceReads = 0
        func readCode() -> String {
            sourceReads += 1
            return code
        }

        let deferred = HighlightedCodeCache.prepareDisplay(
            code: readCode(), language: "swift", isDark: false, deferHighlighting: true, local: local
        )
        XCTAssertEqual(sourceReads, 0)
        XCTAssertNil(deferred.key)
        XCTAssertNil(deferred.shown)

        let missing = HighlightedCodeCache.prepareDisplay(
            code: readCode(), language: "swift", isDark: false, deferHighlighting: false, local: nil
        )
        XCTAssertEqual(sourceReads, 1)
        XCTAssertEqual(missing.key, key)
        XCTAssertNil(missing.shown)

        let active = HighlightedCodeCache.prepareDisplay(
            code: readCode(), language: "swift", isDark: false, deferHighlighting: false, local: local
        )
        XCTAssertEqual(sourceReads, 2)
        XCTAssertEqual(active.key, key)
        XCTAssertEqual(active.shown, local.value)

        var cachedText = AttributedString(code)
        cachedText.foregroundColor = .orange
        _ = HighlightedCodeCache.value(for: key, codeByteCount: code.utf8.count) { cachedText }
        let shared = HighlightedCodeCache.prepareDisplay(
            code: readCode(), language: "swift", isDark: false, deferHighlighting: false, local: nil
        )
        XCTAssertEqual(sourceReads, 3)
        XCTAssertEqual(shared.key, key)
        XCTAssertEqual(shared.shown, cachedText)
    }

    // MARK: - Blocks the shared cache does not keep (Opus review of #126)

    /// What a code block's view goes through: plain text first, highlighted off the main actor,
    /// result held by the view, then `display` on the next body evaluation.
    private func shownAfterHighlighting(_ code: String) -> (before: AttributedString?, after: AttributedString?, highlighted: AttributedString) {
        let key = HighlightedCodeCache.key(code: code, language: "swift", isDark: true)
        var highlighted = AttributedString(code)
        highlighted.foregroundColor = .orange
        let before = HighlightedCodeCache.display(key: key, deferHighlighting: false, local: nil)
        let local = HighlightedCodeCache.highlight(code: code, key: key) { highlighted }
        let after = HighlightedCodeCache.display(key: key, deferHighlighting: false, local: local)
        return (before, after, highlighted)
    }

    func testBlockWithKeyOver17KBIsShownHighlighted() {
        // The size the review found never highlighted: the old key held the code, cost > 17_000.
        let code = String(repeating: "let value = compute(1) // padding\n", count: 600)
        XCTAssertGreaterThan(code.utf8.count, 17_000)
        let shown = shownAfterHighlighting(code)
        XCTAssertNil(shown.before)
        XCTAssertEqual(shown.after, shown.highlighted)
    }

    func testBlockTooLargeToCacheIsStillShownHighlighted() {
        let code = String(repeating: "let value = compute(1) // padding\n", count: 9_000) // ~300 KB
        let shown = shownAfterHighlighting(code)
        let key = HighlightedCodeCache.key(code: code, language: "swift", isDark: true)
        XCTAssertNil(HighlightedCodeCache.cached(key), "the shared cache must not keep this block")
        XCTAssertEqual(shown.after, shown.highlighted)
    }

    func testResolvePrefersSharedThenOwnResultForThisKey() {
        var shared = AttributedString("a"); shared.foregroundColor = .red
        var mine = AttributedString("a"); mine.foregroundColor = .blue
        let local = HighlightedCode(key: "k", value: mine)
        XCTAssertEqual(HighlightedCodeCache.resolve(key: "k", deferHighlighting: false, shared: shared, local: local), shared)
        XCTAssertEqual(HighlightedCodeCache.resolve(key: "k", deferHighlighting: false, shared: nil, local: local), mine)
        // A result for other text (the view was reused for another block) is not shown.
        XCTAssertNil(HighlightedCodeCache.resolve(key: "other", deferHighlighting: false, shared: nil, local: local))
        XCTAssertNil(HighlightedCodeCache.resolve(key: "k", deferHighlighting: true, shared: shared, local: local))
    }

    func testCostScalesWithCodeLength() {
        let small = HighlightedCodeCache.key(code: "a", language: "swift", isDark: true)
        _ = HighlightedCodeCache.value(for: small, codeByteCount: 1) { AttributedString("a") }
        XCTAssertNotNil(HighlightedCodeCache.cached(small))
        // Over the per-entry bound once scaled, even though the key itself is tiny.
        let big = HighlightedCodeCache.key(code: "b", language: "swift", isDark: true)
        _ = HighlightedCodeCache.value(for: big, codeByteCount: 300_000) { AttributedString("b") }
        XCTAssertNil(HighlightedCodeCache.cached(big))
    }

    func testRendersOncePerBlockAndServesLaterLookups() {
        let key = HighlightedCodeCache.key(code: "print(1)", language: "python", isDark: false)
        XCTAssertNil(HighlightedCodeCache.cached(key))
        var renders = 0
        let render = { () -> AttributedString in
            renders += 1
            var value = AttributedString("print(1)")
            value.foregroundColor = .red
            return value
        }
        let first = HighlightedCodeCache.value(for: key, codeByteCount: 8, render: render)
        let second = HighlightedCodeCache.value(for: key, codeByteCount: 8, render: render)
        XCTAssertEqual(renders, 1)
        XCTAssertEqual(first, second)
        XCTAssertEqual(HighlightedCodeCache.cached(key), first)
    }

    func testSignOutClearsHighlightedCodeAndFormulas() {
        let key = HighlightedCodeCache.key(code: "x", language: "swift", isDark: true)
        let formula = #"\alpha + cachePurgeFixture"#
        _ = HighlightedCodeCache.value(for: key, codeByteCount: 1) { AttributedString("x") }
        _ = HCLaTeXMathFormatter.format(formula)
        XCTAssertEqual(HighlightedCodeCache.cachedEntryCount, 1)
        XCTAssertTrue(HCLaTeXMathFormatter.cache.contains(formula))
        ParsedTextCaches.removeAll()
        XCTAssertNil(HighlightedCodeCache.cached(key))
        XCTAssertFalse(HCLaTeXMathFormatter.cache.contains(formula))
    }
}
