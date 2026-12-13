import Foundation
import Testing
@testable import HappyClawCore

/// Review fixes for chunked and folded code blocks: Windows line ends, nested and indented fences,
/// unclosed fences, exports, per-part fold keys, the streamed-block fingerprint and the streaming
/// chunker's cheap extension check.
@Suite("Code block edge cases")
struct CodeBlockEdgeCaseTests {
    private func codeLines(_ count: Int, prefix: String = "let v") -> [String] {
        (0..<count).map { "\(prefix)\($0) = transform(\($0)) // 第 \($0) 行" }
    }

    private let intro = "下面是完整实现，复制后可直接替换原文件。" + String(repeating: "说明", count: 30)
    private let outro = "以上就是全部代码，关键改动在测量部分。" + String(repeating: "总结", count: 30)

    private func answer(_ blocks: [String]) -> String { ([intro] + blocks + [outro]).joined(separator: "\n\n") }

    @Test("CRLF line ends: the fence closes, the prose after it stays prose, no part carries a \\r")
    func windowsLineEnds() throws {
        let lf = answer(["```swift\n" + codeLines(300).joined(separator: "\n") + "\n```", "后面的说明。"])
        let crlf = lf.replacingOccurrences(of: "\n", with: "\r\n")
        let lfParts = HCAnswerParts.split(lf)
        let parts = HCAnswerParts.split(crlf)
        #expect(parts == lfParts)
        #expect(!parts.contains { $0.text.contains("\r") })
        let chunks = parts.compactMap(\.code)
        #expect(chunks.count == 8)
        #expect(chunks.allSatisfy { $0.totalLines == 300 && $0.closingFence == "```" && $0.language == "swift" })
        // Closed at "```\r": the outro is its own prose part, not more code.
        let last = try #require(parts.last)
        #expect(last.code == nil && last.text.contains("关键改动"))
        #expect(HCAnswerParts.partIndex(ofMatch: "第 250 行", in: crlf) == HCAnswerParts.partIndex(ofMatch: "第 250 行", in: lf))
        #expect(HCAnswerParts.partIndex(ofMatch: "关键改动", in: crlf) == parts.count - 1)
        // The cache splits the same way.
        #expect(HCAnswerParts.cached(id: "crlf-\(UUID())", content: crlf) == lfParts)
    }

    @Test("A four-backtick fence wrapping a three-backtick one is one block, inner fences kept")
    func nestedFence() {
        var body = ["说明文档示例："]
        body += ["```swift"] + codeLines(100) + ["```"]
        let text = answer(["````markdown\n" + body.joined(separator: "\n") + "\n````"])
        let parts = HCAnswerParts.split(text)
        let chunks = parts.compactMap(\.code)
        #expect(Set(chunks.map(\.block)) == [0])
        #expect(chunks.allSatisfy { $0.language == "markdown" && $0.totalLines == body.count })
        #expect(chunks.last?.closingFence == "````")
        #expect(HCAnswerParts.code(ofBlock: 0, in: parts) == body.joined(separator: "\n"))
        // The same code `MarkdownReader` gives the whole block.
        let whole = MarkdownReader.parse(text, cacheResult: false).compactMap { block -> String? in
            if case let .codeBlock(_, _, code) = block { return code } else { return nil }
        }
        #expect(whole == [body.joined(separator: "\n")])
    }

    @Test("Fences inside a quote or a list item are never chunked or cut")
    func fencesInQuotesAndLists() {
        let quote = (["```swift"] + codeLines(100) + ["```"]).map { "> " + $0 }.joined(separator: "\n")
        let list = "- 第一步：替换下面的文件\n" + (["```swift"] + codeLines(100) + ["", "```"]).map { "  " + $0 }.joined(separator: "\n")
        for text in [answer([quote]), answer([list]), answer([quote, list])] {
            let parts = HCAnswerParts.split(text)
            #expect(parts.allSatisfy { $0.code == nil })
            // Every cut is outside the quote and the list: each starts a part of its own whole.
            for part in parts where part.text.contains("let v0 =") {
                #expect(part.text.contains("// 第 99 行"))
            }
        }
    }

    @Test("A trailing line break before an unclosed fence: chunks hold exactly the reader's lines")
    func unclosedTrailingNewline() {
        let code = codeLines(130)
        let text = intro + "\n\n```swift\n" + code.joined(separator: "\n") + "\n"
        let parts = HCAnswerParts.split(text)
        let chunks = parts.compactMap(\.code)
        let read = MarkdownReader.parse(text, cacheResult: false).compactMap { block -> String? in
            if case let .codeBlock(_, _, code) = block { return code } else { return nil }
        }
        #expect(read.count == 1)
        #expect(HCAnswerParts.code(ofBlock: 0, in: parts) == read.first)
        #expect(chunks.first?.totalLines == read.first.map { HCCodeChunking.lines($0).count })
        #expect(chunks.last?.closingFence == nil)
    }

    @Test("Exports never fold; split parts key their blocks apart")
    func exportAndPartKeys() {
        #expect(!HCCodeFold.isFoldable(lineCount: 300, isStreaming: false, exportMode: true))
        #expect(HCCodeFold.isFoldable(lineCount: 300, isStreaming: false, exportMode: false))
        #expect(HCCodeFold.shownLineCount(300, isExpanded: false, isStreaming: false, exportMode: true) == 300)
        #expect(HCCodeFold.stateKey(markdownBlock: 0) == "code:b0")
        #expect(HCCodeFold.stateKey(markdownBlock: 0, part: 1) != HCCodeFold.stateKey(markdownBlock: 0, part: 2))
        #expect(HCCodeFold.stateKey(markdownBlock: 0, part: 0) != HCCodeFold.stateKey(markdownBlock: 0))
        #expect(HCCodeFold.stateKey(markdownBlock: 1, part: 0) != HCCodeFold.stateKey(chunkedBlock: 1))
    }

    @Test("One fingerprint for a block streaming, chunked and whole; CR ignored; others differ")
    func fingerprint() {
        let code = codeLines(300).joined(separator: "\n")
        let streaming = HCStreamingCodeChunks()
        let sealed = streaming.update(code).sealed
        let parts = HCAnswerParts.split(answer(["```swift\n" + code + "\n```"]))
        let firstChunk = parts.first { $0.code?.isFirst == true }?.text ?? ""
        let print = HCCodeFold.fingerprint(code)
        #expect(HCCodeFold.fingerprint(sealed[0]) == print)
        #expect(HCCodeFold.fingerprint(firstChunk) == print)
        #expect(HCCodeFold.fingerprint(code.replacingOccurrences(of: "\n", with: "\r\n")) == print)
        #expect(HCCodeFold.fingerprint(codeLines(300, prefix: "var w").joined(separator: "\n")) != print)
        #expect(streaming.lineCount == 300)
    }

    @Test("The Markdown code block a search match starts in")
    func searchBlock() {
        let text = "开头说明，第 1 段。\n\n```swift\n" + codeLines(80).joined(separator: "\n") + "\n```\n\n结尾的第 2 段。"
        #expect(HCCodeFold.markdownCodeBlock(holdingMatch: "第 70 行", in: text) == 1)
        #expect(HCCodeFold.markdownCodeBlock(holdingMatch: "结尾", in: text) == nil)
        #expect(HCCodeFold.markdownCodeBlock(holdingMatch: "开头", in: text) == nil)
        #expect(HCCodeFold.markdownCodeBlock(holdingMatch: "不存在", in: text) == nil)
        #expect(HCCodeFold.markdownCodeBlock(holdingMatch: "", in: text) == nil)
    }

    @Test("A streaming chunker takes a longer code with the same end as an extension, else starts over")
    func streamingExtensionCheck() {
        let full = codeLines(130).joined(separator: "\n")
        let chunks = HCStreamingCodeChunks()
        let half = String(full.prefix(full.count / 2))
        let first = chunks.update(half).sealed
        #expect(!first.isEmpty)
        // Same text again: nothing re-cut.
        #expect(chunks.update(half).sealed == first)
        let grown = chunks.update(full)
        #expect(Array(grown.sealed.prefix(first.count)) == first)
        #expect((grown.sealed + [grown.tail]).joined(separator: "\n") == full)
        // Longer, but its bytes where the last code ended differ: a different block.
        let other = codeLines(140, prefix: "var y").joined(separator: "\n")
        let rewritten = chunks.update(other)
        #expect(rewritten.sealed.first?.hasPrefix("var y0") == true)
        #expect((rewritten.sealed + [rewritten.tail]).joined(separator: "\n") == other)
        #expect(chunks.lineCount == 140)
    }
}
