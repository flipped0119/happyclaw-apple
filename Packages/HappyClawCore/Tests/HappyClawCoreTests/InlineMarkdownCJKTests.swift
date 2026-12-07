import Foundation
import XCTest
@testable import HappyClawCore

final class InlineMarkdownCJKTests: XCTestCase {
    private func boldRuns(_ raw: String) -> [String] {
        guard let attributed = InlineMarkdown.attributed(raw) else { return [] }
        return attributed.runs.compactMap { run in
            guard run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true else { return nil }
            return String(attributed[run.range].characters)
        }
    }

    private func plain(_ raw: String) -> String {
        InlineMarkdown.attributed(raw).map { String($0.characters) } ?? raw
    }

    func testBoldClosingAfterCJKPunctuationFollowedByLetter() {
        let raw = "**你昨晚确实登录了，而且成功发布了。**我之前只凭状态检查就停下"
        XCTAssertEqual(boldRuns(raw), ["你昨晚确实登录了，而且成功发布了。"])
        XCTAssertEqual(plain(raw), "你昨晚确实登录了，而且成功发布了。我之前只凭状态检查就停下")
    }

    func testBoldOpeningBeforeCJKPunctuationPrecededByLetter() {
        let raw = "请看**「重点」**部分"
        XCTAssertEqual(boldRuns(raw), ["「重点」"])
        XCTAssertFalse(plain(raw).contains("\u{200B}"))
        XCTAssertFalse(plain(raw).contains("*"))
    }

    func testAlreadyWorkingCJKBoldIsUnchanged() {
        XCTAssertEqual(boldRuns("**账号记录还在**：catbus 能列出"), ["账号记录还在"])
    }

    func testASCIIMarkdownAndCodeSpansAreUntouched() {
        XCTAssertEqual(InlineMarkdown.cjkFlankingFixed("a **b.**c and `x。**y`").1, false)
        XCTAssertEqual(InlineMarkdown.cjkFlankingFixed("代码 `结论。**后面` 保持原样").0, "代码 `结论。**后面` 保持原样")
        XCTAssertEqual(plain("`结论。**后面`"), "结论。**后面")
    }

    func testPlainPreviewStripsMarkdownMarkers() {
        XCTAssertEqual(
            InlineMarkdown.plainPreview("下面是一套面向 **iOS (App Store 上架)** 的完整技术方案。核心设计原则是：**端侧优先、端云"),
            "下面是一套面向 iOS (App Store 上架) 的完整技术方案。核心设计原则是：端侧优先、端云"
        )
        XCTAssertEqual(InlineMarkdown.plainPreview("## 标题\n- 第一项 `code`\n> 引用"), "标题 第一项 code 引用")
        XCTAssertEqual(InlineMarkdown.plainPreview("查到了。**拍摄时间是昨天**，并非实时"), "查到了。拍摄时间是昨天，并非实时")
    }
}
