import Foundation
import Testing
@testable import HappyClawCore

/// Huge fenced code blocks cut into line chunks (`HCCodeChunking`), their fold state
/// (`HCCodeFold`) and the streaming tail (`HCStreamingCodeChunks`).
@Suite("Code block chunks")
struct CodeBlockChunkTests {
    private func codeLines(_ count: Int, prefix: String = "let v") -> [String] {
        (0..<count).map { "\(prefix)\($0) = transform(\($0)) // 第 \($0) 行" }
    }

    private func fence(_ lines: [String], info: String = "swift", marker: String = "```", closed: Bool = true) -> String {
        ([marker + info] + lines + (closed ? [marker] : [])).joined(separator: "\n")
    }

    private let intro = "下面是完整实现，复制后可直接替换原文件。" + String(repeating: "说明", count: 30)
    private let outro = "以上就是全部代码，关键改动在测量部分。" + String(repeating: "总结", count: 30)

    /// The answer back from its parts: line chunks of one block join with a line break, every
    /// other boundary is the blank line the answer was cut at.
    private func rejoin(_ parts: [HCAnswerPart]) -> String {
        var out = ""
        for (n, part) in parts.enumerated() {
            if n > 0 {
                let previous = parts[n - 1].code
                out += previous != nil && part.code?.block == previous?.block ? "\n" : "\n\n"
            }
            out += part.markdown
        }
        return out
    }

    @Test("A block over 60 lines is cut every 40 lines; a short last chunk joins the one before")
    func chunkBoundaries() {
        #expect(HCCodeChunking.ranges(lineCount: 0) == [0..<0])
        #expect(HCCodeChunking.ranges(lineCount: 60) == [0..<60])
        #expect(HCCodeChunking.ranges(lineCount: 61) == [0..<40, 40..<61])
        #expect(HCCodeChunking.ranges(lineCount: 85) == [0..<40, 40..<85])
        #expect(HCCodeChunking.ranges(lineCount: 90) == [0..<40, 40..<80, 80..<90])
        #expect(HCCodeChunking.ranges(lineCount: 120) == [0..<40, 40..<80, 80..<120])
        let huge = HCCodeChunking.ranges(lineCount: 1_500)
        #expect(huge.count == 38)
        #expect(huge.first == 0..<40)
        #expect(huge.last == 1_480..<1_500)
        // Contiguous, covering every line once.
        #expect(zip(huge, huge.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
    }

    @Test("A huge fence becomes parts of its own that keep the fence, language and every line")
    func splitsHugeFence() {
        let lines = codeLines(300)
        let text = [intro, fence(lines, info: "swift"), outro].joined(separator: "\n\n")
        let parts = HCAnswerParts.split(text)
        #expect(rejoin(parts) == text)
        let chunks = parts.compactMap(\.code)
        #expect(chunks.count == 8)
        #expect(parts.first?.code == nil && parts.last?.code == nil)
        #expect(chunks.allSatisfy { $0.language == "swift" && $0.block == 0 && $0.totalLines == 300 && $0.count == 8 })
        #expect(chunks.map(\.index) == Array(0..<8))
        #expect(chunks.map(\.firstLine) == stride(from: 0, to: 300, by: 40).map { $0 })
        let codeParts = parts.filter { $0.code != nil }
        #expect(codeParts.first?.markdown.hasPrefix("```swift\nlet v0 ") == true)
        #expect(codeParts.last?.markdown.hasSuffix("// 第 299 行\n```") == true)
        // Chunk text is the code lines only.
        #expect(codeParts.first?.text.components(separatedBy: "\n") == Array(lines[0..<40]))
        #expect(codeParts.last?.text.components(separatedBy: "\n") == Array(lines[280..<300]))
        #expect(!codeParts.contains { $0.text.contains("```") })
    }

    @Test("Tilde fences, info strings and an unclosed fence at the end are kept")
    func fenceVariants() {
        let tilde = [intro, fence(codeLines(120), info: "python title=x", marker: "~~~~"), outro].joined(separator: "\n\n")
        let tildeParts = HCAnswerParts.split(tilde)
        #expect(rejoin(tildeParts) == tilde)
        #expect(tildeParts.compactMap(\.code).first?.language == "python title=x")

        let open = [intro, fence(codeLines(130), info: "", closed: false)].joined(separator: "\n\n")
        let openParts = HCAnswerParts.split(open)
        #expect(rejoin(openParts) == open)
        #expect(openParts.last?.code?.isLast == true)
        #expect(openParts.last?.markdown.hasSuffix("// 第 129 行") == true)
        #expect(openParts.compactMap(\.code).first?.language == "")

        // Two huge blocks are blocks 0 and 1.
        let two = [intro, fence(codeLines(70)), outro, fence(codeLines(80), info: "go"), outro].joined(separator: "\n\n")
        let twoParts = HCAnswerParts.split(two)
        #expect(rejoin(twoParts) == two)
        #expect(Set(twoParts.compactMap(\.code?.block)) == [0, 1])
        #expect(twoParts.compactMap(\.code).filter { $0.block == 1 }.allSatisfy { $0.language == "go" })
    }

    @Test("Blocks up to 60 lines, indented fences and fences glued to text are not chunked")
    func leavesOtherFencesWhole() {
        let short = [intro, fence(codeLines(60)), outro, intro, outro].joined(separator: "\n\n")
        #expect(HCAnswerParts.split(short).allSatisfy { $0.code == nil })
        let glued = intro + "\n\n" + fence(codeLines(100)) + "\n紧跟在代码后的一段话"
        #expect(HCAnswerParts.split(glued).allSatisfy { $0.code == nil })
        let indented = intro + "\n\n" + fence(codeLines(100)).components(separatedBy: "\n").map { "  " + $0 }.joined(separator: "\n")
        #expect(HCAnswerParts.split(indented).allSatisfy { $0.code == nil })
        // A Mermaid source is drawn as a diagram: never cut into code chunks, whatever its length.
        let mermaid = [intro, fence(codeLines(100, prefix: "A --> B"), info: " Mermaid "), outro, intro].joined(separator: "\n\n")
        let mermaidParts = HCAnswerParts.split(mermaid)
        #expect(mermaidParts.allSatisfy { $0.code == nil })
        #expect(mermaidParts.isEmpty || mermaidParts.map(\.markdown).joined(separator: "\n\n") == mermaid)
        let mermaidWithArgs = [intro, fence(codeLines(100, prefix: "A --> B"), info: "mermaid title=\"arch\""), outro, intro].joined(separator: "\n\n")
        #expect(HCAnswerParts.split(mermaidWithArgs).allSatisfy { $0.code == nil })
        let mermaidWithTab = [intro, fence(codeLines(100, prefix: "A --> B"), info: "mermaid\ttitle=arch"), outro, intro].joined(separator: "\n\n")
        #expect(HCAnswerParts.split(mermaidWithTab).allSatisfy { $0.code == nil })
        #expect(!HCAnswerParts.split(mermaid.replacingOccurrences(of: " Mermaid ", with: "js")).allSatisfy { $0.code == nil })
    }

    @Test("A huge fence after a list is still cut out; the list stays whole")
    func cutsAfterList() {
        let list = (0..<12).map { "- 列表项 \($0)" }.joined(separator: "\n")
        let text = [intro, list, fence(codeLines(100)), outro].joined(separator: "\n\n")
        let parts = HCAnswerParts.split(text)
        #expect(rejoin(parts) == text)
        #expect(parts.compactMap(\.code).count == 3)
        #expect(parts.filter { $0.code == nil && $0.text.contains("- 列表项 0") }.count == 1)
        #expect(parts.contains { $0.code == nil && $0.text.contains("- 列表项 0") && $0.text.contains("- 列表项 11") })
    }

    @Test("Copy takes the whole block, joined from its chunks")
    func wholeBlockCopy() {
        let lines = codeLines(1_500)
        let text = [intro, fence(lines), outro, fence(codeLines(70, prefix: "var w"), info: "rust")].joined(separator: "\n\n")
        let parts = HCAnswerParts.split(text)
        #expect(HCAnswerParts.code(ofBlock: 0, in: parts) == lines.joined(separator: "\n"))
        #expect(HCAnswerParts.code(ofBlock: 1, in: parts) == codeLines(70, prefix: "var w").joined(separator: "\n"))
        #expect(HCAnswerParts.code(ofBlock: 2, in: parts) == nil)
        #expect(HCAnswerParts.code(ofBlock: 0, in: []) == nil)
    }

    @Test("A search hit inside a huge block maps to the chunk holding its line")
    func searchHitChunk() {
        let text = [intro, fence(codeLines(300)), outro].joined(separator: "\n\n")
        let parts = HCAnswerParts.split(text)
        func chunk(of index: Int) -> Int? { parts.indices.contains(index) ? parts[index].code?.index : nil }
        #expect(chunk(of: HCAnswerParts.partIndex(ofMatch: "v0 = ", in: text)) == 0)
        #expect(chunk(of: HCAnswerParts.partIndex(ofMatch: "第 39 行", in: text)) == 0)
        #expect(chunk(of: HCAnswerParts.partIndex(ofMatch: "第 40 行", in: text)) == 1)
        #expect(chunk(of: HCAnswerParts.partIndex(ofMatch: "第 250 行", in: text)) == 6)
        #expect(chunk(of: HCAnswerParts.partIndex(ofMatch: "第 299 行", in: text)) == 7)
        // The opening fence line belongs to the first chunk, the prose around it to its own parts.
        #expect(chunk(of: HCAnswerParts.partIndex(ofMatch: "```swift", in: text)) == 0)
        #expect(HCAnswerParts.partIndex(ofMatch: "下面是完整实现", in: text) == 0)
        #expect(HCAnswerParts.partIndex(ofMatch: "关键改动", in: text) == parts.count - 1)
    }

    @Test("A collapsed block shows only its first chunk; expanding one block leaves the other")
    func visibleParts() {
        let text = [intro, fence(codeLines(130)), outro, fence(codeLines(90)), outro].joined(separator: "\n\n")
        let parts = HCAnswerParts.split(text)
        let all = Array(parts.indices)
        let collapsed = HCAnswerParts.visiblePartIndices(parts) { _ in false }
        #expect(collapsed.count == all.count - (4 - 1) - (3 - 1))
        #expect(collapsed.allSatisfy { parts[$0].code.map { $0.index == 0 } ?? true })
        #expect(HCAnswerParts.visiblePartIndices(parts) { _ in true } == all)
        var asked: [Int] = []
        let firstOpen = HCAnswerParts.visiblePartIndices(parts) { block in asked.append(block); return block == 0 }
        #expect(asked == [0, 1])
        #expect(firstOpen.filter { parts[$0].code?.block == 0 }.count == 4)
        #expect(firstOpen.filter { parts[$0].code?.block == 1 }.count == 1)
    }

    @Test("Fold policy: over 60 settled lines show 30 until expanded; streaming shows all")
    func foldPolicy() {
        #expect(!HCCodeFold.isFoldable(lineCount: 60, isStreaming: false))
        #expect(HCCodeFold.isFoldable(lineCount: 61, isStreaming: false))
        #expect(!HCCodeFold.isFoldable(lineCount: 1_500, isStreaming: true))
        #expect(HCCodeFold.shownLineCount(300, isExpanded: false, isStreaming: false) == 30)
        #expect(HCCodeFold.shownLineCount(300, isExpanded: true, isStreaming: false) == 300)
        #expect(HCCodeFold.shownLineCount(300, isExpanded: false, isStreaming: true) == 300)
        #expect(HCCodeFold.shownLineCount(40, isExpanded: false, isStreaming: false) == 40)
        let code = codeLines(100).joined(separator: "\n")
        #expect(HCCodeFold.prefix(code, lines: 30) == codeLines(30).joined(separator: "\n")[...])
        #expect(HCCodeFold.prefix("a\nb", lines: 30) == "a\nb")
        #expect(HCCodeFold.prefix("", lines: 30) == "")
        #expect(HCCodeFold.stateKey(chunkedBlock: 2) != HCCodeFold.stateKey(markdownBlock: 2))
    }

    @Test("A streaming block keeps its sealed chunks and rebuilds only the open tail")
    func streamingTail() {
        let lines = codeLines(130)
        let chunks = HCStreamingCodeChunks()
        // Grow it a few characters at a time, as a stream does.
        let full = lines.joined(separator: "\n")
        var previousSealed: [String] = []
        var shown = ""
        for end in stride(from: 0, through: full.utf8.count, by: 7) {
            let prefix = String(decoding: full.utf8.prefix(end), as: UTF8.self)
            let result = chunks.update(prefix)
            // Sealed chunks never change once sealed: only appended to.
            #expect(Array(result.sealed.prefix(previousSealed.count)) == previousSealed)
            previousSealed = result.sealed
            #expect((result.sealed + [result.tail]).joined(separator: "\n") == prefix)
            #expect(result.tail.split(separator: "\n", omittingEmptySubsequences: false).count <= HCCodeChunking.linesPerChunk)
            shown = prefix
        }
        let final = chunks.update(full)
        #expect(final.sealed.count == 3)
        #expect(shown.utf8.count <= full.utf8.count)
        // The sealed chunks are the settled block's chunks: their highlighting carries over.
        let settled = HCCodeChunking.ranges(lineCount: 130).map { lines[$0].joined(separator: "\n") }
        #expect(Array(settled.prefix(3)) == final.sealed)
        #expect(settled.last == final.tail)
        // A fresh chunker (a recycled row's first frame) cuts the same chunks as the grown one.
        let fresh = HCStreamingCodeChunks().update(full)
        #expect(fresh.sealed == final.sealed && fresh.tail == final.tail)

        // A rewrite that is not an extension starts over.
        let other = chunks.update(codeLines(50, prefix: "var x").joined(separator: "\n"))
        #expect(other.sealed.count == 1)
        #expect(other.sealed.first?.hasPrefix("var x0") == true)
        #expect(chunks.update("").sealed.isEmpty)
        #expect(chunks.update("").tail == "")
    }
}
