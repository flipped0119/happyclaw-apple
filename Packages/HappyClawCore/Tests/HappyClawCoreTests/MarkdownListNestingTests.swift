import Foundation
import Testing
@testable import HappyClawCore

struct MarkdownListNestingTests {
    /// Depth of each list item, in block order.
    private func depths(_ content: String) -> [Int] {
        let map = MarkdownReader.listDepths(content)
        return MarkdownReader.parse(content, cacheResult: false).compactMap { map[$0.id] }
    }

    @Test func nestedBulletsFollowIndentation() {
        let md = "- a\n  - b\n    - c\n  - d\n- e"
        #expect(depths(md) == [0, 1, 2, 1, 0])
    }

    @Test func orderedListWithNestedBulletsAndTasks() {
        let md = "1. one\n2. two\n   - child\n   - [x] done\n3. three"
        #expect(depths(md) == [0, 0, 1, 1, 0])
    }

    @Test func tabsCountAsFourColumns() {
        #expect(MarkdownReader.indentColumns("\t- x") == 4)
        #expect(MarkdownReader.indentColumns("  \t- x") == 4)
        #expect(depths("- a\n\t- b") == [0, 1])
    }

    @Test func anotherBlockEndsTheList() {
        // The paragraph closes the first list: the indented item after it starts a new top level.
        let md = "- a\n  - b\n\nText\n\n  - c"
        #expect(depths(md) == [0, 1, 0])
    }

    @Test func blankLinesInsideAListKeepNesting() {
        #expect(depths("- a\n\n  - b") == [0, 1])
    }

    @Test func depthIsCapped() {
        let md = (0..<10).map { String(repeating: "  ", count: $0) + "- item" }.joined(separator: "\n")
        #expect(depths(md).max() == MarkdownReader.maxListDepth)
    }

    @Test func noListsGiveNoDepths() {
        #expect(MarkdownReader.listDepths("# Title\n\nplain").isEmpty)
        #expect(MarkdownReader.listDepths("").isEmpty)
    }

    @Test func idsMatchTheParser() {
        let md = "# H\n\n- a\n  - b\n\n```\ncode\n```\n1. x"
        let ids = Set(MarkdownReader.listDepths(md).keys)
        let listIDs = Set(MarkdownReader.parse(md, cacheResult: false).compactMap { block -> Int? in
            switch block {
            case .bullet, .numbered, .task: return block.id
            default: return nil
            }
        })
        #expect(ids == listIDs)
    }
}
