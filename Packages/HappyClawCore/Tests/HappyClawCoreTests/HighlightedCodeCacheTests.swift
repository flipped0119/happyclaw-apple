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
        let first = HighlightedCodeCache.value(for: key, render: render)
        let second = HighlightedCodeCache.value(for: key, render: render)
        XCTAssertEqual(renders, 1)
        XCTAssertEqual(first, second)
        XCTAssertEqual(HighlightedCodeCache.cached(key), first)
    }

    func testSignOutClearsHighlightedCode() {
        let key = HighlightedCodeCache.key(code: "x", language: "swift", isDark: true)
        _ = HighlightedCodeCache.value(for: key) { AttributedString("x") }
        XCTAssertEqual(HighlightedCodeCache.cachedEntryCount, 1)
        ParsedTextCaches.removeAll()
        XCTAssertNil(HighlightedCodeCache.cached(key))
    }
}
