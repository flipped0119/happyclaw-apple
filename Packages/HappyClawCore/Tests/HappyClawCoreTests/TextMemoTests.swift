import XCTest
@testable import HappyClawCore

final class TextMemoTests: XCTestCase {
    func testHitDoesNotRebuild() {
        let memo = TextMemo<Int>(capacity: 4)
        var builds = 0
        XCTAssertEqual(memo.value(for: "a") { builds += 1; return 1 }, 1)
        XCTAssertEqual(memo.value(for: "a") { builds += 1; return 2 }, 1)
        XCTAssertEqual(builds, 1)
    }

    func testEvictsLeastRecentlyUsedNotOldestInserted() {
        let memo = TextMemo<String>(capacity: 2)
        _ = memo.value(for: "a") { "A" }
        _ = memo.value(for: "b") { "B" }
        _ = memo.value(for: "a") { "rebuilt" } // touch a: b is now least recent
        _ = memo.value(for: "c") { "C" }
        XCTAssertEqual(memo.count, 2)
        XCTAssertEqual(memo.value(for: "a") { "rebuilt" }, "A")
        XCTAssertEqual(memo.value(for: "b") { "rebuilt" }, "rebuilt")
    }

    func testEvictsATenthOfCapacityAtOnceKeepingRecentEntries() {
        let memo = TextMemo<Int>(capacity: 20)
        for index in 0..<20 {
            _ = memo.value(for: "k\(index)") { index }
        }
        _ = memo.value(for: "k0") { -1 } // touch k0: k1 and k2 are now least recent
        _ = memo.value(for: "new") { 99 }
        XCTAssertEqual(memo.count, 19, "a full cache evicts a batch of capacity / 10 entries")
        XCTAssertEqual(memo.value(for: "k0") { -1 }, 0)
        XCTAssertEqual(memo.value(for: "k3") { -1 }, 3)
        XCTAssertEqual(memo.value(for: "new") { -1 }, 99)
    }

    func testHoldsLongSessionWorthOfEntries() {
        let memo = TextMemo<Int>()
        var builds = 0
        for round in 0..<2 {
            for index in 0..<300 {
                _ = memo.value(for: "message \(index)") { builds += 1; return index }
            }
            XCTAssertEqual(builds, 300, "round \(round) must reuse every cached parse")
        }
    }

    func testRespectsTotalAndPerEntryCost() {
        let memo = TextMemo<Int>(capacity: 100, maxTotalCost: 10, maxEntryCost: 6)
        _ = memo.value(for: "123456") { 1 }
        _ = memo.value(for: "abcdef") { 2 } // 12 > 10: evicts the first
        XCTAssertEqual(memo.count, 1)
        _ = memo.value(for: "too-long-entry") { 3 }
        XCTAssertEqual(memo.count, 1, "oversized sources are computed but not retained")
    }

    func testRemoveAllDropsEntriesAndFreesCost() {
        let memo = TextMemo<Int>(capacity: 100, maxTotalCost: 12, maxEntryCost: 6)
        _ = memo.value(for: "123456") { 1 }
        _ = memo.value(for: "abcdef") { 2 }
        memo.removeAll()
        XCTAssertEqual(memo.count, 0)
        XCTAssertEqual(memo.value(for: "123456") { 3 }, 3, "cleared entries are rebuilt")
        _ = memo.value(for: "ghijkl") { 4 }
        XCTAssertEqual(memo.count, 2, "the freed cost budget is available again")
    }

    func testTextCacheResetRejectsAnInFlightBuild() {
        let memo = TextMemo<Int>()
        let result = memo.value(for: "同一文本") {
            // 构建在锁外运行，在这里重置可以精确覆盖清理与回填的交错。
            memo.removeAll()
            return 1
        }
        XCTAssertEqual(result, 1)
        XCTAssertNil(memo.cachedValue(for: "同一文本"))
        XCTAssertEqual(memo.value(for: "同一文本") { 2 }, 2)
    }

    func testOldTextCacheBuildKeepsItsResultWithoutReplacingNewEntry() {
        let memo = TextMemo<Int>()
        let old = memo.value(for: "同一文本") {
            memo.removeAll()
            XCTAssertEqual(memo.value(for: "同一文本") { 2 }, 2)
            return 1
        }
        XCTAssertEqual(old, 1)
        XCTAssertEqual(memo.cachedValue(for: "同一文本"), 2)
    }

    func testInlineMarkdownIsCachedAndParsesInlineSyntax() throws {
        let first = try XCTUnwrap(InlineMarkdown.attributed("**粗体** 与 `code`"))
        XCTAssertEqual(String(first.characters), "粗体 与 code")
        XCTAssertEqual(InlineMarkdown.attributed("**粗体** 与 `code`"), first)
    }
}
