import Foundation
import HappyClawCore
import Testing

@Suite("Workspace chunked preview policy: line/diff/Markdown chunking and scroll-phase selection")
struct WorkspaceChunkedPreviewPolicyTests {
    // MARK: - Line Splitting & Chunking Boundaries

    @Test func splitLinesPreservesEmptyInputEmptyLinesAndTrailingNewlines() {
        #expect(WorkspaceTextChunking.splitLines("") == [""])
        #expect(WorkspaceTextChunking.splitLines("\n") == ["", ""])
        #expect(WorkspaceTextChunking.splitLines("single") == ["single"])
        #expect(WorkspaceTextChunking.splitLines("a\n") == ["a", ""])
        #expect(WorkspaceTextChunking.splitLines("a\n\nb\n\n") == ["a", "", "b", "", ""])
        #expect(WorkspaceTextChunking.splitLines("\n\n") == ["", "", ""])
    }

    @Test func splitLinesNormalizesCRLFAndCRLosslessly() {
        #expect(WorkspaceTextChunking.splitLines("a\r\nb\r\n") == ["a", "b", ""])
        #expect(WorkspaceTextChunking.splitLines("a\r\n\r\nb") == ["a", "", "b"])
        #expect(WorkspaceTextChunking.splitLines("a\rb\rc") == ["a", "b", "c"])
        #expect(WorkspaceTextChunking.splitLines("中文\r\n😀🚀\n\r\nend") == ["中文", "😀🚀", "", "end"])
    }

    @Test func chunkBoundariesCoverExactAndPartialMultiples() {
        let exact8 = (1...8).map { "line \($0)" }.joined(separator: "\n")
        let doc8 = WorkspaceTextChunking.chunk(exact8)
        #expect(doc8.totalLines == 8)
        #expect(doc8.chunks.count == 1)
        #expect(doc8.chunks[0].id == 0)
        #expect(doc8.chunks[0].startLine == 1)
        #expect(doc8.chunks[0].endLine == 8)
        #expect(doc8.chunks[0].gutterText == "1\n2\n3\n4\n5\n6\n7\n8")
        #expect(doc8.chunks[0].joinedText == exact8)

        let nineLines = (1...9).map { "line \($0)" }.joined(separator: "\n")
        let doc9 = WorkspaceTextChunking.chunk(nineLines)
        #expect(doc9.totalLines == 9)
        #expect(doc9.chunks.count == 2)
        #expect(doc9.chunks[0].startLine == 1)
        #expect(doc9.chunks[0].endLine == 8)
        #expect(doc9.chunks[1].id == 1)
        #expect(doc9.chunks[1].startLine == 9)
        #expect(doc9.chunks[1].endLine == 9)
        #expect(doc9.chunks[1].gutterText == "9")
        #expect(doc9.chunks[0].hasNonASCII == false)
        #expect(doc9.chunks.flatMap(\.lines).joined(separator: "\n") == nineLines)

        let cjkDoc = WorkspaceTextChunking.chunk("let ascii = 1\n// 中文注释\n")
        #expect(cjkDoc.chunks[0].hasNonASCII == true)

        let diffWithCJK = WorkspaceDiffChunking.parseAndChunk("@@ -1,1 +1,2 @@\n let a = 1\n+let b = \"中文\"")
        #expect(diffWithCJK.last?.hasNonASCII == true)
        #expect(diffWithCJK.first?.hasNonASCII == false)

        // Trailing newline creates line 10 as empty line in chunk 1; displayText pads empty lines to " ".
        let withTrailingNewline = nineLines + "\n"
        let docTrailing = WorkspaceTextChunking.chunk(withTrailingNewline)
        #expect(docTrailing.totalLines == 10)
        #expect(docTrailing.chunks.count == 2)
        #expect(docTrailing.chunks[1].lines == ["line 9", ""])
        #expect(docTrailing.chunks[1].joinedText == "line 9\n")
        #expect(docTrailing.chunks[1].displayText == "line 9\n ")
        #expect(docTrailing.chunks.flatMap(\.lines).joined(separator: "\n") == withTrailingNewline)
    }

    @Test func chunkClampsNonPositiveChunkSizeToOne() {
        let doc = WorkspaceTextChunking.chunk("a\nb\nc", linesPerChunk: 0)
        #expect(doc.chunks.count == 3)
        #expect(doc.chunks.map(\.startLine) == [1, 2, 3])
        #expect(doc.chunks.map(\.endLine) == [1, 2, 3])
    }

    @Test func large300KBFileChunksCleanlyAndPreservesAllLines() {
        let sampleLine = "func processItem(_ id: Int) -> String { return \"value-\\(id)\" } // 注释"
        let lineCount = 4_000
        let content = (1...lineCount).map { "\(sampleLine) #\($0)" }.joined(separator: "\n") + "\n"
        #expect(content.utf8.count > 250_000)

        let doc = WorkspaceTextChunking.chunk(content)
        #expect(doc.totalLines == lineCount + 1)
        #expect(doc.gutterDigits == 4)
        #expect(doc.chunks.count == (lineCount + 1 + 7) / 8)
        #expect(doc.chunks.map(\.id) == Array(doc.chunks.indices))
        #expect(doc.chunks.first?.startLine == 1)
        #expect(doc.chunks.last?.endLine == lineCount + 1)
        #expect(doc.chunks.flatMap(\.lines).joined(separator: "\n") == content)
    }

    // MARK: - Unified Diff Chunking

    @Test func diffChunkingGroupsSameKindRunsUpToEightLines() {
        var diffLines = [
            "diff --git a/App.swift b/App.swift",
            "--- a/App.swift",
            "+++ b/App.swift",
            "@@ -1,3 +1,13 @@",
            " let keep = 1",
        ]
        for idx in 1...10 {
            diffLines.append("+let added\(idx) = \(idx)")
        }
        diffLines.append("-let removed = 0")
        let diff = diffLines.joined(separator: "\r\n")

        let chunks = WorkspaceDiffChunking.parseAndChunk(diff)
        #expect(chunks.map(\.id) == Array(chunks.indices))
        // 3 header lines -> 1 hunk -> 1 context -> 8 additions -> 2 additions -> 1 deletion = 6 chunks
        #expect(chunks.count == 6)
        #expect(chunks[0].kind == .header && chunks[0].lines.count == 3)
        #expect(chunks[1].kind == .hunk && chunks[1].lines.count == 1)
        #expect(chunks[2].kind == .context && chunks[2].lines.count == 1)
        #expect(chunks[3].kind == .addition && chunks[3].lines.count == 8)
        #expect(chunks[4].kind == .addition && chunks[4].lines.count == 2)
        #expect(chunks[5].kind == .deletion && chunks[5].lines.count == 1)
        #expect(chunks.flatMap(\.lines).count == diffLines.count)
    }

    // MARK: - Markdown Chunking

    @Test func markdownChunkingKeepsMermaidAndRegularFencesIntactAndSplitsGiantFences() {
        let regularCodeLines = (1...80).map { "let v\($0) = \($0)" }
        let giantCodeLines = (1...450).map { "print(\($0))" }
        let mermaidLines = ["flowchart TD"] + (1...220).map { "  A\($0) --> A\($0 + 1)" }
        let longParagraph = (1...120).map { "Paragraph line \($0): " + String(repeating: "word ", count: 10) }.joined(separator: "\n")
        let markdown = """
        # Title

        ![one](img/1.png)
        ![two](img/2.png)

        ```mermaid title="arch"
        \(mermaidLines.joined(separator: "\n"))
        ```

        ```python
        \(regularCodeLines.joined(separator: "\n"))
        ```

        ```swift
        \(giantCodeLines.joined(separator: "\n"))
        ```

        \(longParagraph)

        - item a
          - nested item b
        """

        let chunks = WorkspaceMarkdownChunking.chunk(markdown)
        #expect(chunks.map(\.id) == Array(chunks.indices))

        // Gallery chunk should group the 2 consecutive images.
        let galleries = chunks.filter {
            if case .imageGallery(let blocks) = $0.content { return blocks.count == 2 }
            return false
        }
        #expect(galleries.count == 1)

        // Mermaid diagram (> 200 lines, even with info-string attributes) is NEVER split.
        let mermaidChunks: [String] = chunks.compactMap {
            if case .block(.codeBlock(_, let lang, let code)) = $0.content, lang.hasPrefix("mermaid") {
                return code
            }
            return nil
        }
        #expect(mermaidChunks.count == 1)
        #expect(mermaidChunks[0] == mermaidLines.joined(separator: "\n"))

        // Regular 80-line code block stays intact as a single card/Copy block.
        let pythonChunks: [String] = chunks.compactMap {
            if case .block(.codeBlock(_, let lang, let code)) = $0.content, lang == "python" {
                return code
            }
            return nil
        }
        #expect(pythonChunks.count == 1)
        #expect(pythonChunks[0] == regularCodeLines.joined(separator: "\n"))

        // Giant 450-line code block splits into 3 chunks (200 + 200 + 50 lines).
        let swiftChunks: [String] = chunks.compactMap {
            if case .block(.codeBlock(_, let lang, let code)) = $0.content, lang == "swift" {
                return code
            }
            return nil
        }
        #expect(swiftChunks.count == 3)
        #expect(swiftChunks.joined(separator: "\n") == giantCodeLines.joined(separator: "\n"))

        // Oversized multi-line paragraph splits into multiple paragraph chunks without losing text.
        let paraChunks: [String] = chunks.compactMap {
            if case .block(.paragraph(_, let text)) = $0.content, text.contains("Paragraph line") {
                return text
            }
            return nil
        }
        #expect(paraChunks.count > 1)
        #expect(paraChunks.joined(separator: "\n") == longParagraph)

        #expect(WorkspaceMarkdownChunking.chunk("").isEmpty)
    }

    // MARK: - Scroll-Phase Selection Deferral Policy

    @Test func smallFilesKeepSelectionAlwaysEnabledDuringScroll() {
        var state = WorkspacePreviewScrollSelectionPolicy.State.forText("let x = 1\nlet y = 2", lineCount: 2)
        #expect(state.defersSelectionDuringScroll == false)
        #expect(state.selectionEnabled == true)

        let movingGen = state.handleScrollActivity(.moving)
        #expect(movingGen == nil)
        #expect(state.selectionEnabled == true)

        let idleGen = state.handleScrollActivity(.idle)
        #expect(idleGen == nil)
        #expect(state.selectionEnabled == true)
    }

    @Test func largeFilesDisableSelectionWhileScrollingAndRestoreAfterIdleGeneration() {
        var state = WorkspacePreviewScrollSelectionPolicy.State.forText(String(repeating: "a", count: 10_000), lineCount: 200)
        #expect(state.defersSelectionDuringScroll == true)
        #expect(state.selectionEnabled == true)

        // Start scrolling -> disables selection immediately.
        #expect(state.handleScrollActivity(.moving) == nil)
        #expect(state.selectionEnabled == false)

        // Stop scrolling -> returns generation 1, stays disabled until 200ms elapses.
        let gen1 = state.handleScrollActivity(.idle)
        #expect(gen1 != nil)
        #expect(state.selectionEnabled == false)

        // Resume scrolling before 200ms finishes -> invalidates gen1.
        #expect(state.handleScrollActivity(.moving) == nil)
        #expect(state.selectionEnabled == false)
        #expect(state.handleIdleRestoreElapsed(generation: gen1!) == false)
        #expect(state.selectionEnabled == false)

        // Settle again -> gen2 is valid, stale gen1 still rejected.
        let gen2 = state.handleScrollActivity(.idle)
        #expect(gen2 != nil)
        #expect(gen2 != gen1)
        #expect(state.handleIdleRestoreElapsed(generation: gen1!) == false)
        #expect(state.selectionEnabled == false)

        #expect(state.handleIdleRestoreElapsed(generation: gen2!) == true)
        #expect(state.selectionEnabled == true)
    }

    @Test func markdownAndDiffPoliciesEnableDeferralAboveThresholds() {
        let smallMD = WorkspacePreviewScrollSelectionPolicy.State.forMarkdown("# hi", chunkCount: 2)
        #expect(smallMD.defersSelectionDuringScroll == false)

        let largeMD = WorkspacePreviewScrollSelectionPolicy.State.forMarkdown("# hi", chunkCount: 25)
        #expect(largeMD.defersSelectionDuringScroll == true)

        let smallDiff = WorkspacePreviewScrollSelectionPolicy.State.forDiff(lineCount: 20)
        #expect(smallDiff.defersSelectionDuringScroll == false)

        let largeDiff = WorkspacePreviewScrollSelectionPolicy.State.forDiff(lineCount: 120)
        #expect(largeDiff.defersSelectionDuringScroll == true)
    }
}
