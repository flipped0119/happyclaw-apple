import CoreGraphics
import Testing
import HappyClawCore
@testable import HappyClawChatUI

struct ShareCardTrimTests {
    typealias Trim = HCShareCardTrim

    @Test func prefixEndsOnAWholeCharacter() {
        #expect(Trim.prefix("abc", maxBytes: 10) == "abc")
        #expect(Trim.prefix("长长长", maxBytes: 7) == "长长") // 3 bytes each
        #expect(Trim.prefix("a😀b", maxBytes: 4) == "a") // the emoji is 4 bytes
        #expect(Trim.prefix("长", maxBytes: 0).isEmpty)
    }

    @Test func longTextBlocksAreCutWithAnEllipsis() {
        let long = String(repeating: "长", count: 1_000)
        for block in [MarkdownBlock.paragraph(id: 1, text: long), .heading(id: 1, level: 2, text: long),
                      .bullet(id: 1, text: long), .blockquote(id: 1, text: long), .math(id: 1, source: long),
                      .codeBlock(id: 1, language: "swift", code: long)] {
            let result = Trim.trim(block, maxBytes: 300)
            #expect(result.cut)
            #expect(Trim.textBytes(result.block) <= 300 + 4)
            #expect(result.block.id == 1)
        }
        let short = MarkdownBlock.paragraph(id: 2, text: "短")
        #expect(Trim.trim(short, maxBytes: 300).block == short)
        #expect(!Trim.trim(.divider(id: 3), maxBytes: 0).cut)
    }

    @Test func tablesKeepWholeRowsWithinTheBudget() {
        let rows = (0..<100).map { ["第 \($0) 行", String(repeating: "x", count: 50)] }
        let result = Trim.trim(.table(id: 1, headers: ["A", "B"], rows: rows), maxBytes: 600)
        guard case .table(_, let headers, let kept, _) = result.block else { Issue.record("not a table"); return }
        #expect(result.cut && headers == ["A", "B"])
        #expect(!kept.isEmpty && kept.count < 100)
        #expect(kept == Array(rows.prefix(kept.count)))
        #expect(Trim.textBytes(result.block) <= 600)
        // One row larger than the budget is kept with its cells cut.
        let huge = Trim.trim(.table(id: 1, headers: ["A"], rows: [[String(repeating: "y", count: 5_000)]]), maxBytes: 100)
        #expect(Trim.textBytes(huge.block) <= 100 + 4)
    }

    @Test func firstCappedBlockEndsTheReply() {
        let blocks: [MarkdownBlock] = [.paragraph(id: 1, text: "a"), .paragraph(id: 2, text: String(repeating: "b", count: 500)),
                                       .paragraph(id: 3, text: "c")]
        let result = Trim.capped(blocks, maxBytes: 100)
        #expect(result.cut)
        #expect(result.blocks.map(\.id) == [1, 2])
        #expect(Trim.capped(blocks, maxBytes: 1_000).blocks == blocks)
        #expect(!Trim.capped(blocks, maxBytes: 1_000).cut)
    }

    @Test func fillEstimateGrowsWithTheRoomAndStaysCapped() {
        let small = Trim.bytesFilling(height: 100, width: 656)
        #expect(small > 0 && small < Trim.bytesFilling(height: 400, width: 656))
        // Generous: 16 pt CJK text at 28 pt lines needs far fewer bytes than estimated.
        #expect(small >= Int(100 / 28 + 1) * Int(656 / 16) * 3)
        #expect(Trim.bytesFilling(height: 1_000_000, width: 656) == Trim.maxBlockBytes)
        #expect(Trim.bytesFilling(height: -5, width: 656) > 0)
        #expect(Trim.bytesFilling(height: .infinity, width: 656) == Trim.maxBlockBytes)
    }
}
