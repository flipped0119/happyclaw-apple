import CoreGraphics
import Foundation
import SwiftUI
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures
import HappyClawChatUI

/// Huge code blocks in the chat list: chunk rows, their fold state, where the list lands when a
/// block folds, and the views' value inputs (#long-code).
@Suite("Code block chunk rows and folds")
@MainActor
struct ChatCodeFoldTests {
    private func reply(_ codeLines: Int, blocks: Int = 1) -> String {
        let intro = "下面是完整实现。" + String(repeating: "说明", count: 40)
        var parts = [intro]
        for block in 0..<blocks {
            let lines = (0..<codeLines).map { "    let v\($0) = transform(\($0)) // 块 \(block) 第 \($0) 行" }
            parts.append("```swift\n" + lines.joined(separator: "\n") + "\n```")
            parts.append("第 \(block) 块之后的说明。")
        }
        return parts.joined(separator: "\n\n")
    }

    private func message(_ id: String, _ content: String) -> ChatMessage {
        ChatMessage(id: id, chatJid: "c", sender: "s", senderName: "S", content: content, timestamp: "t", isFromMe: true)
    }

    @Test("Collapsed blocks show one chunk row; the fold flag of one block opens only that block")
    func foldFlagsDriveRows() {
        let content = reply(300, blocks: 2)
        let parts = HCAnswerParts.split(content)
        let store = ChatRowUIStateStore()
        let isExpanded: (String, () -> Int?) -> Bool = { store.isCodeExpanded(ChatRowUIStateStore.key(scope: "m", part: $0), fingerprint: $1) }
        let collapsed = ChatCollectionCodeFold.visibleParts(parts, isExpanded: isExpanded)
        #expect(collapsed.count == parts.count - 2 * 7)
        store.set(ChatRowUIStateStore.key(scope: "m", part: HCCodeFold.stateKey(chunkedBlock: 1)), true)
        let second = ChatCollectionCodeFold.visibleParts(parts, isExpanded: isExpanded)
        #expect(second.count == collapsed.count + 7)
        #expect(second.filter { parts[$0].code?.block == 0 }.count == 1)
        // Another message's flags do not leak in.
        store.set(ChatRowUIStateStore.key(scope: "other", part: HCCodeFold.stateKey(chunkedBlock: 0)), true)
        #expect(ChatCollectionCodeFold.visibleParts(parts, isExpanded: isExpanded) == second)

        var layout = ChatCollectionLayoutInput(isLoadingPlaceholder: false, messageIds: ["m"], showsLiveTurn: false,
                                               hasOlderMessages: false, showsLiveNotice: false, chatError: nil)
        layout.partIndices = ["m": collapsed]
        let rows = layout.itemIDs()
        #expect(rows.count == collapsed.count)
        #expect(rows.first == .message("m"))
    }

    @Test("A fold maps to its block's first chunk row; unknown folds land nowhere")
    func foldRequest() {
        let content = reply(120, blocks: 2)
        let parts = ["m": HCAnswerParts.split(content)]
        let header = parts["m"]?.firstIndex { $0.code?.block == 1 && $0.code?.isFirst == true }
        let event = ChatRowUIStateStore.FoldEvent(scope: "m", part: HCCodeFold.stateKey(chunkedBlock: 1), expanding: true, token: 3)
        #expect(ChatCollectionCodeFold.request(for: event, parts: parts)
            == ChatCollectionFoldRequest(header: .row(ofMessage: "m", part: header ?? -1), expanding: true, token: 3))
        #expect(ChatCollectionCodeFold.request(for: nil, parts: parts) == nil)
        let elsewhere = ChatRowUIStateStore.FoldEvent(scope: "x", part: event.part, expanding: false, token: 4)
        #expect(ChatCollectionCodeFold.request(for: elsewhere, parts: parts) == nil)
        let whole = ChatRowUIStateStore.FoldEvent(scope: "m", part: HCCodeFold.stateKey(markdownBlock: 1), expanding: false, token: 5)
        #expect(ChatCollectionCodeFold.request(for: whole, parts: parts) == nil)
    }

    @Test("Fold events count up and code scroll state is one object per block")
    func storeFoldEvents() {
        let store = ChatRowUIStateStore()
        #expect(store.lastFold == nil)
        store.noteFold(scope: "m", part: "code:c0", expanding: true)
        store.noteFold(scope: "m", part: "code:c0", expanding: false)
        #expect(store.lastFold == .init(scope: "m", part: "code:c0", expanding: false, token: 2))
        store.noteFold(scope: nil, part: "code:c0", expanding: true)
        store.noteFold(scope: "", part: "code:c0", expanding: true)
        #expect(store.lastFold?.token == 2)
        #expect(store.codeScroll("a") === store.codeScroll("a"))
        #expect(store.codeScroll("a") !== store.codeScroll("b"))
    }

    @Test("A search hit in a code chunk names its block's fold key")
    func searchHitOpensBlock() {
        let content = reply(300)
        let parts = HCAnswerParts.split(content)
        let hit = HCAnswerParts.partIndex(ofMatch: "第 250 行", in: content)
        #expect(parts[hit].code?.index == 6)
        #expect(ChatCollectionCodeFold.foldKeyHolding(part: hit, in: parts) == HCCodeFold.stateKey(chunkedBlock: 0))
        #expect(ChatCollectionCodeFold.foldKeyHolding(part: 0, in: parts) == nil)
        #expect(ChatCollectionCodeFold.foldKeyHolding(part: 99, in: parts) == nil)
        #expect(ChatCollectionLayoutInput.searchHitPart(in: message("m", content), query: "第 250 行") == hit)
    }

    /// Insets 47 at the top, 34 at the bottom, a 700 pt viewport.
    private func geometry(offset: CGFloat, content: CGFloat = 10_000) -> ChatCollectionGeometry {
        ChatCollectionGeometry(contentOffsetY: offset, contentHeight: content, boundsHeight: 700, insetTop: 47, insetBottom: 34)
    }

    @Test("Expanding keeps the header where it was on screen, even scrolled above the viewport")
    func expandKeepsPosition() {
        // Header on screen: rows inserted below it, nothing above moved: offset stays.
        #expect(ChatCollectionCodeFold.landingOffset(
            expanding: true, headerMinYBefore: 1_300, offsetBefore: 1_000, headerMinYAfter: 1_300, geometry: geometry(offset: 1_000)
        ) == nil)
        // The list moved the offset (UIKit compensation) or the header moved: put it back on screen.
        #expect(ChatCollectionCodeFold.landingOffset(
            expanding: true, headerMinYBefore: 1_300, offsetBefore: 1_000, headerMinYAfter: 1_300, geometry: geometry(offset: 1_120)
        ) == 1_000)
        #expect(ChatCollectionCodeFold.landingOffset(
            expanding: true, headerMinYBefore: 1_300, offsetBefore: 1_000, headerMinYAfter: 1_360, geometry: geometry(offset: 1_000)
        ) == 1_060)
        // Header above the viewport (the reader sees the end of the collapsed chunk): unchanged.
        #expect(ChatCollectionCodeFold.landingOffset(
            expanding: true, headerMinYBefore: 800, offsetBefore: 1_000, headerMinYAfter: 800, geometry: geometry(offset: 1_000)
        ) == nil)
    }

    @Test("Collapsing keeps a visible header still and brings a scrolled-past header to the top")
    func collapseKeepsHeader() {
        #expect(ChatCollectionCodeFold.landingOffset(
            expanding: false, headerMinYBefore: 1_300, offsetBefore: 1_000, headerMinYAfter: 1_300, geometry: geometry(offset: 1_000)
        ) == nil)
        // Reading deep inside the block: its header was 4,000 pt above.
        #expect(ChatCollectionCodeFold.landingOffset(
            expanding: false, headerMinYBefore: 1_000, offsetBefore: 5_000, headerMinYAfter: 1_000, geometry: geometry(offset: 5_000)
        ) == CGFloat(953))
        // Exactly at the top edge counts as visible.
        #expect(ChatCollectionCodeFold.landingOffset(
            expanding: false, headerMinYBefore: 1_047, offsetBefore: 1_000, headerMinYAfter: 1_047, geometry: geometry(offset: 1_000)
        ) == nil)
        // Clamped to the content that is left.
        #expect(ChatCollectionCodeFold.landingOffset(
            expanding: false, headerMinYBefore: 1_000, offsetBefore: 5_000, headerMinYAfter: 1_000, geometry: geometry(offset: 900, content: 1_200)
        ) == CGFloat(534))
    }

    @Test("A continuing code chunk closes the row gap; other later parts keep a block gap")
    func partInsets() {
        let parts = HCAnswerParts.split(reply(300))
        let chunks = parts.indices.filter { parts[$0].code != nil }
        #expect(ChatMessageRow.partTopInset(nil) == 0)
        #expect(ChatMessageRow.partTopInset(ChatMessageTextPart(index: 0, parts: parts)) == 0)
        #expect(ChatMessageRow.partTopInset(ChatMessageTextPart(index: chunks[0], parts: parts)) == -6)
        #expect(ChatMessageRow.partTopInset(ChatMessageTextPart(index: chunks[1], parts: parts)) == -ChatCollectionMetrics.rowSpacing)
        #expect(ChatMessageRow.partTopInset(ChatMessageTextPart(index: parts.count - 1, parts: parts)) == -6)
    }

    @Test("Highlighting only colours code: same characters, no font, so no height change")
    func highlightKeepsMetrics() {
        let code = (0..<40).map { "let v\($0) = \"字符串\" // 注释 \($0)" }.joined(separator: "\n")
        let highlighted = HCSyntaxHighlighter.highlight(code, language: "swift", isDark: false)
        #expect(String(highlighted.characters) == code)
        for run in highlighted.runs {
            #expect(run.font == nil)
            #expect(run.swiftUI.font == nil)
        }
        #expect(highlighted.runs.contains { $0.foregroundColor != nil })
    }

    @Test("Code views compare by their value inputs")
    func viewEquality() {
        let text = HCHighlightedCodeText(code: "a", language: "swift")
        #expect(text == HCHighlightedCodeText(code: "a", language: "swift"))
        #expect(text != HCHighlightedCodeText(code: "a", language: "swift", selectable: false))
        #expect(text != HCHighlightedCodeText(code: "b", language: "swift"))
        let block = MarkdownBlock.codeBlock(id: 0, language: "swift", code: "a")
        let view = MarkdownBlockView(block: block, sealed: false, allowSelection: false, exportMode: false, browserURL: nil)
        #expect(view != MarkdownBlockView(block: block, sealed: false, isStreaming: true, allowSelection: false, exportMode: false, browserURL: nil))
        #expect(HCDiffCodeText(code: "+a") == HCDiffCodeText(code: "+a"))
        #expect(HCDiffCodeText(code: "+a") != HCDiffCodeText(code: "-a"))
    }

    @Test("Diff and patch chunks keep their red/green runs; other languages are highlighted")
    func diffChunksStayDiffs() {
        #expect(HCDiffCodeText.isDiff("diff"))
        #expect(HCDiffCodeText.isDiff(" Patch "))
        #expect(!HCDiffCodeText.isDiff("swift"))
        #expect(!HCDiffCodeText.isDiff(""))
        // A chunk edge inside a run of added lines leaves two runs of the same kind.
        let patch = (0..<80).map { $0 < 50 ? "+added \($0)" : " context \($0)" }
        let first = HCDiffRun.runs(in: patch[0..<40].joined(separator: "\n"))
        let second = HCDiffRun.runs(in: patch[40..<80].joined(separator: "\n"))
        #expect(first.map(\.kind) == [.added])
        #expect(second.map(\.kind) == [.added, .context])
        // A collapsed diff chunk shows the first `collapsedLines` lines only.
        let shown = HCCodeFold.prefix(patch.joined(separator: "\n"), lines: HCCodeFold.collapsedLines)
        #expect(shown.split(separator: "\n", omittingEmptySubsequences: false).count == HCCodeFold.collapsedLines)
    }

    /// RGBA bytes of `image`, row by row.
    private func pixels(_ image: CGImage) -> (bytes: [UInt8], width: Int)? {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (bytes, width) : nil
    }

    @Test("Stacked chunk backgrounds draw unbroken side lines across the seam")
    func seamKeepsSideLines() throws {
        let rowHeight: CGFloat = 40
        let view = VStack(spacing: 0) {
            HCCodeBlockBackground(isTop: true, isBottom: false).frame(height: rowHeight)
            HCCodeBlockBackground(isTop: false, isBottom: true).frame(height: rowHeight)
        }
        .frame(width: 100)
        .padding(10)
        .background(Color.white)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 4
        let image = try #require(renderer.cgImage)
        let (bytes, width) = try #require(pixels(image))
        func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(bytes[(y * width + x) * 4..<(y * width + x) * 4 + 4]) }
        let scale = Int(renderer.scale)
        let mid = (10 + Int(rowHeight / 2)) * scale
        // The left side line: the first column, from the edge in, that is neither page nor fill.
        let page = pixel(2, mid)
        let fill = pixel(width / 2, mid)
        let line = try #require((10 * scale - 2..<20 * scale).first { pixel($0, mid) != page && pixel($0, mid) != fill })
        let seam = (10 + Int(rowHeight)) * scale
        for y in seam - 2 * scale..<seam + 2 * scale {
            #expect(pixel(line, y) == pixel(line, mid), "side line broken at y=\(y)")
        }
    }

    @Test("Opening a code block to read stops the list following the bottom")
    func disclosureStopsFollowing() {
        let pin = ChatRowPin()
        var stopped = 0
        pin.stopFollowingBottom = { stopped += 1 }
        pin.holdForDisclosure()
        #expect(stopped == 1)
        #expect(pin.isSettling)
        pin.hold()
        #expect(stopped == 1)
    }

    @Test("Split image messages strip placeholders before chunking, keeping code chunks intact and cleaning trailing prose")
    func splitImageMessagePreservesCodePlaceholdersAndStripsTrailingPlaceholders() throws {
        var codeLines = (0..<70).map { "    let line\($0) = \"payload-\($0)-" + String(repeating: "x", count: 40) + "\"" }
        codeLines[0] = "[图片]"
        codeLines[1] = "[图片: inside-code.png]"
        let raw = "```swift\n" + codeLines.joined(separator: "\n") + "\n```\n\n结尾说明文字。\n[图片: trailing.png]"
        let imageAttachment = MessageAttachment(type: "image", data: "iVBORw0KGgo=", mimeType: "image/png", name: "photo.png")
        #expect(imageAttachment.isImage)
        let msg = ChatMessage(
            id: "img-code-split",
            chatJid: "c",
            sender: "s",
            senderName: "S",
            content: raw,
            timestamp: "t",
            isFromMe: true,
            attachments: [imageAttachment]
        )

        let displayContent = ChatCollectionLayoutInput.displayContent(for: msg)
        let parts = ChatCollectionLayoutInput.parts(for: msg)
        #expect(parts.count >= 3)

        let firstPart = ChatMessageTextPart(index: 0, parts: parts)
        let firstCode = try #require(firstPart.part.code)
        #expect(firstCode.isFirst)
        let firstPresentation = ChatMessageRow.bodyPresentation(
            strippedMessageContent: displayContent,
            attachments: msg.attachments,
            part: firstPart
        )
        #expect(firstPresentation.showsCodeChunk)
        #expect(!firstPresentation.showsProseBody)
        #expect(firstPresentation.renderedBodyText.contains("[图片]"))
        #expect(firstPresentation.renderedBodyText.contains("[图片: inside-code.png]"))

        let copiedBlock = try #require(HCAnswerParts.code(ofBlock: firstCode.block, in: parts))
        #expect(copiedBlock.contains("[图片]"))
        #expect(copiedBlock.contains("[图片: inside-code.png]"))

        let lastPart = ChatMessageTextPart(index: parts.count - 1, parts: parts)
        #expect(lastPart.part.code == nil)
        #expect(lastPart.text.contains("结尾说明文字。"))
        #expect(!lastPart.text.contains("[图片: trailing.png]"))
    }

    @Test("A long code block whose first 40 lines are blank keeps its first chunk row and expand control visible")
    func blankFirstCodeChunkKeepsFoldEntryVisible() throws {
        let blankLines = Array(repeating: "", count: 40)
        let realLines = (40..<100).map { "    let item\($0) = computeValue(\($0)) // " + String(repeating: "代码说明", count: 8) }
        let raw = "```swift\n" + (blankLines + realLines).joined(separator: "\n") + "\n```"
        let msg = message("blank-head-code", raw)

        let displayContent = ChatCollectionLayoutInput.displayContent(for: msg)
        let parts = ChatCollectionLayoutInput.parts(for: msg)
        #expect(parts.count >= 3)

        let visibleCollapsed = ChatCollectionCodeFold.visibleParts(parts) { _, _ in false }
        #expect(visibleCollapsed == [0])

        let firstPart = ChatMessageTextPart(index: 0, parts: parts, lastVisible: visibleCollapsed.last)
        let firstCode = try #require(firstPart.part.code)
        #expect(firstCode.isFirst)
        #expect(!firstPart.text.contains { !$0.isWhitespace })

        let presentation = ChatMessageRow.bodyPresentation(
            strippedMessageContent: displayContent,
            attachments: msg.attachments,
            part: firstPart
        )
        #expect(presentation.showsCodeChunk)
        #expect(!presentation.showsProseBody)
        #expect(presentation.hasVisibleMessageText)
        #expect(ChatCodeChunkView.layout(firstCode, collapsed: true).bottomButton)

        // Pure image placeholder without code chunks still hides prose and message actions.
        let imageOnly = ChatMessageRow.bodyPresentation(
            strippedMessageContent: "",
            attachments: [MessageAttachment(type: "image", data: "iVBORw0KGgo=", mimeType: "image/png", name: "a.png")],
            part: nil
        )
        #expect(!imageOnly.showsCodeChunk)
        #expect(!imageOnly.showsProseBody)
        #expect(!imageOnly.hasVisibleMessageText)
    }
}
