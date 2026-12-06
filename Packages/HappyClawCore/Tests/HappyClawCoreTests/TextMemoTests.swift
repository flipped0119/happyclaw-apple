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

    func testInlineMarkdownIsCachedAndParsesInlineSyntax() throws {
        let first = try XCTUnwrap(InlineMarkdown.attributed("**粗体** 与 `code`"))
        XCTAssertEqual(String(first.characters), "粗体 与 code")
        XCTAssertEqual(InlineMarkdown.attributed("**粗体** 与 `code`"), first)
    }
}
