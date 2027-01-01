import CoreGraphics
import Foundation
import Observation
import SwiftUI
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawChatUI

/// Review fixes for long code blocks in the chat list: exports, stale folds, blocks watched while
/// streaming, per-part fold keys, search keys per engine, chunk controls, VoiceOver labels and
/// the chunks' shared horizontal scroll.
@Suite("Code block fold review fixes")
@MainActor
struct ChatCodeFoldReviewTests {
    private func codeLines(_ count: Int, tag: String = "") -> [String] {
        (0..<count).map { "    let v\($0) = transform(\($0)) // \(tag)第 \($0) 行" }
    }

    private let intro = "下面是完整实现。" + String(repeating: "说明", count: 40)

    private func height(_ view: some View, width: CGFloat = 420) throws -> CGFloat {
        let renderer = ImageRenderer(content: view.frame(width: width))
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        let image = try #require(renderer.cgImage)
        return CGFloat(image.height) / renderer.scale
    }

    @Test("Exports never fold: every line of a 300-line block is drawn")
    func exportNeverFolds() throws {
        let code = codeLines(300).joined(separator: "\n")
        #expect(!MarkdownCodeBlockView.folds(lineCount: 300, isStreaming: false, exportMode: true))
        #expect(MarkdownCodeBlockView.folds(lineCount: 300, isStreaming: false, exportMode: false))
        let exported = try height(MarkdownCodeBlockView(language: "swift", code: code, exportMode: true))
        let chat = try height(MarkdownCodeBlockView(language: "swift", code: code))
        #expect(exported > chat * 4)
        // The share card's Markdown path, and a whole reply in export mode.
        let content = "```swift\n" + code + "\n```"
        let exportProse = try height(MarkdownProseText(content: content, allowSelection: false, exportMode: true))
        let chatProse = try height(MarkdownProseText(content: content, allowSelection: false))
        #expect(exportProse > chatProse * 4)
    }

    private func take(_ landing: inout ChatCollectionFoldLanding, _ token: Int?, isChange: Bool) -> Bool {
        landing.take(token, isChange: isChange)
    }

    @Test("A fold made before a list existed never lands in it; each later fold lands once")
    func staleFoldToken() {
        // A list (re)built while the store still holds fold 7.
        var rebuilt = ChatCollectionFoldLanding()
        rebuilt.prime(7)
        rebuilt.prime(9)
        #expect(!take(&rebuilt, 7, isChange: true))
        // A new fold waits for a structural change, then lands once.
        #expect(!take(&rebuilt, 8, isChange: false))
        #expect(take(&rebuilt, 8, isChange: true))
        #expect(!take(&rebuilt, 8, isChange: true))
        #expect(!take(&rebuilt, nil, isChange: true))
        // A list that saw no fold yet takes the first one.
        var fresh = ChatCollectionFoldLanding()
        fresh.prime(nil)
        #expect(take(&fresh, 1, isChange: true))
        // Nothing lands before the list saw a model.
        var unprimed = ChatCollectionFoldLanding()
        #expect(!take(&unprimed, 1, isChange: true))
    }

    @Test("A block watched while streaming opens expanded once settled; the reader can still collapse it")
    func streamedBlockStaysOpen() {
        let code = codeLines(300).joined(separator: "\n")
        let store = ChatRowUIStateStore()
        let chunks = HCStreamingCodeChunks()
        // Under the threshold: not noted yet.
        chunks.update(codeLines(50).joined(separator: "\n"))
        MarkdownCodeBlockView.noteIfLong(chunks, in: store)
        #expect(!chunks.notedLong)
        chunks.update(code)
        MarkdownCodeBlockView.noteIfLong(chunks, in: store)
        #expect(chunks.notedLong)

        let content = [intro, "```swift\n" + code + "\n```", "后面的说明。"].joined(separator: "\n\n")
        let parts = HCAnswerParts.split(content)
        let visible = ChatCollectionCodeFold.visibleParts(parts) {
            store.isCodeExpanded(ChatRowUIStateStore.key(scope: "final-id", part: $0), fingerprint: $1)
        }
        #expect(visible == Array(parts.indices))
        // The same block drawn whole (one-row reply, Mac table).
        var local = false
        let whole = ChatRowUIStateStore.codeBinding(
            store, scope: "final-id", part: HCCodeFold.stateKey(markdownBlock: 1),
            fingerprint: { HCCodeFold.fingerprint(code) }, fallback: Binding(get: { local }, set: { local = $0 })
        )
        #expect(whole.wrappedValue)
        whole.wrappedValue = false
        #expect(!whole.wrappedValue)
        // A block nobody watched stays collapsed.
        let other = codeLines(300, tag: "别的").joined(separator: "\n")
        #expect(!store.isCodeExpanded("x|code:b0") { HCCodeFold.fingerprint(other) })
        // Bounded.
        for n in 0..<(ChatRowUIStateStore.streamedLongCodeLimit + 1) { store.noteStreamedLongCode(n) }
        #expect(!store.isCodeExpanded("y|code:b0") { HCCodeFold.fingerprint(code) })
    }

    /// Two list items, each holding a 70-line fence (never chunked), in different parts.
    private func listedBlocksReply() -> String {
        func item(_ tag: String) -> String {
            "- \(tag)步：替换下面的文件\n" + (["```swift"] + codeLines(70, tag: tag) + ["```"]).map { "  " + $0 }.joined(separator: "\n")
        }
        return [intro, item("A"), "第一段说明。" + String(repeating: "展开", count: 60),
                "第二段说明。" + String(repeating: "展开", count: 60), item("B"), "结束。"].joined(separator: "\n\n")
    }

    @Test("Within a split reply, code blocks of different parts have different fold keys")
    func partFoldKeys() throws {
        let content = listedBlocksReply()
        let parts = HCAnswerParts.split(content)
        let partA = try #require(parts.firstIndex { $0.text.contains("A第 0 行") })
        let partB = try #require(parts.firstIndex { $0.text.contains("B第 0 行") })
        #expect(partA != partB)
        let keyA = ChatCollectionCodeFold.foldKey(forSearch: "A第 65 行", messageId: "m", content: content, rowsSplit: true)
        let keyB = ChatCollectionCodeFold.foldKey(forSearch: "B第 65 行", messageId: "m", content: content, rowsSplit: true)
        #expect(keyA != nil && keyB != nil && keyA != keyB)
        #expect(keyA?.hasPrefix("code:p\(partA)b") == true)
        #expect(keyB?.hasPrefix("code:p\(partB)b") == true)
        // The views key them the same way.
        let block = MarkdownBlock.codeBlock(id: 1, language: "swift", code: "a")
        let view = MarkdownBlockView(block: block, sealed: true, allowSelection: false, exportMode: false, browserURL: nil, foldPart: partA)
        #expect(view != MarkdownBlockView(block: block, sealed: true, allowSelection: false, exportMode: false, browserURL: nil, foldPart: partB))
    }

    @Test("A search hit names the fold key the engine draws: chunk rows on iOS, whole blocks on the Mac")
    func searchKeysPerEngine() {
        let content = [intro, "```swift\n" + codeLines(300).joined(separator: "\n") + "\n```", "结尾。"].joined(separator: "\n\n")
        #expect(ChatCollectionCodeFold.foldKey(forSearch: "第 250 行", messageId: "m", content: content, rowsSplit: true)
            == HCCodeFold.stateKey(chunkedBlock: 0))
        // The Mac table draws the reply as one row: its block 1 (after the intro paragraph).
        #expect(ChatCollectionCodeFold.foldKey(forSearch: "第 250 行", messageId: "m", content: content, rowsSplit: false)
            == HCCodeFold.stateKey(markdownBlock: 1))
        #expect(ChatCollectionCodeFold.foldKey(forSearch: "结尾", messageId: "m", content: content, rowsSplit: false) == nil)
        #expect(ChatCollectionCodeFold.foldKey(forSearch: "结尾", messageId: "m", content: content, rowsSplit: true) == nil)
        #expect(ChatCollectionCodeFold.foldKey(forSearch: "", messageId: "m", content: content, rowsSplit: true) == nil)
        // A short reply with a long, short-lined block is one row on iOS too.
        let short = "看这里：\n\n```\n" + (0..<80).map { "x\($0)" }.joined(separator: "\n") + "\n```"
        #expect(ChatCollectionCodeFold.foldKey(forSearch: "x75", messageId: "s", content: short, rowsSplit: true)
            == HCCodeFold.stateKey(markdownBlock: 1))
    }

    @Test("Chunk controls: collapsed only the first chunk shows its control; expanded, header and last chunk")
    func chunkControls() {
        func chunk(_ index: Int, of count: Int) -> HCCodeChunk {
            HCCodeChunk(language: "swift", block: 0, index: index, count: count, firstLine: index * 40, totalLines: count * 40)
        }
        let first = chunk(0, of: 3), middle = chunk(1, of: 3), last = chunk(2, of: 3)
        #expect(ChatCodeChunkView.layout(first, collapsed: true)
            == .init(cutsLines: true, isBottom: true, bottomButton: true, headerCollapse: false))
        // A later chunk drawn while collapsed (on its way out) draws no control and no fade.
        #expect(ChatCodeChunkView.layout(middle, collapsed: true)
            == .init(cutsLines: false, isBottom: false, bottomButton: false, headerCollapse: false))
        #expect(ChatCodeChunkView.layout(last, collapsed: true)
            == .init(cutsLines: false, isBottom: true, bottomButton: false, headerCollapse: false))
        #expect(ChatCodeChunkView.layout(first, collapsed: false)
            == .init(cutsLines: false, isBottom: false, bottomButton: false, headerCollapse: true))
        #expect(ChatCodeChunkView.layout(last, collapsed: false)
            == .init(cutsLines: false, isBottom: true, bottomButton: true, headerCollapse: false))
        #expect(HCCodeChunkAccessibility.label(language: "swift", index: 1, count: 3) == "swift 代码块第 2/3 段")
        #expect(HCCodeChunkAccessibility.label(language: " ", index: 0, count: 8) == "代码块第 1/8 段")
        #expect(HCCodeFoldButton.accessibilityLabel(totalLines: 300, isExpanded: false) == "展开全部 300 行代码")
    }

    @Test("A fold asks the block's first chunk to take VoiceOver focus")
    func foldFocusRequest() {
        let store = ChatRowUIStateStore()
        #expect(store.foldFocus.key == nil)
        store.requestFoldFocus("m|code:c0")
        #expect(store.foldFocus.key == "m|code:c0")
    }

    @Test("A block's chunks share one horizontal scroll; its width follows the widest chunk, down too")
    func sharedHorizontalScroll() {
        let store = ChatRowUIStateStore()
        let key = ChatRowUIStateStore.key(scope: "m", part: HCCodeFold.stateKey(chunkedBlock: 0))
        let a = store.codeScroll(key), b = store.codeScroll(key)
        #expect(a === b)
        a.offset = 120
        #expect(b.offset == 120)
        a.report(width: 300, chunk: 0)
        b.report(width: 500, chunk: 1)
        #expect(a.contentWidth == 500)
        b.report(width: 200, chunk: 1)
        #expect(a.contentWidth == 300)
        a.report(width: 300.2, chunk: 0)
        #expect(a.contentWidth == 300)
    }

    @Test("Code scroll states are dropped least recently used first, never the ones in use")
    func codeScrollEviction() {
        let store = ChatRowUIStateStore()
        let kept = store.codeScroll("kept")
        for n in 0..<(ChatRowUIStateStore.flagLimit + 10) {
            _ = store.codeScroll("k\(n)")
            if n.isMultiple(of: 100) { _ = store.codeScroll("kept") }
        }
        #expect(store.codeScroll("kept") === kept)
        #expect(store.codeScrollCount <= ChatRowUIStateStore.flagLimit)
        #expect(store.codeScrollCount > ChatRowUIStateStore.flagLimit / 2)
    }

    private final class Fired: @unchecked Sendable {
        var value = false
    }

    @Test("Collapsing a block that opened expanded because it streamed re-renders what read it")
    func autoExpandedBlockIsObserved() {
        let store = ChatRowUIStateStore()
        store.noteStreamedLongCode(42)
        let key = ChatRowUIStateStore.key(scope: "m", part: HCCodeFold.stateKey(chunkedBlock: 0))
        let fired = Fired()
        let expanded = withObservationTracking {
            store.isCodeExpanded(key) { 42 }
        } onChange: {
            fired.value = true
        }
        #expect(expanded)
        store.setCode(key, false)
        #expect(fired.value)
        #expect(!store.isCodeExpanded(key) { 42 })
    }

    @Test("Pruning switched-off flags keeps a reader's collapse of a streamed block")
    func pruneKeepsCollapsedCode() {
        let store = ChatRowUIStateStore()
        store.noteStreamedLongCode(42)
        let key = ChatRowUIStateStore.key(scope: "m", part: HCCodeFold.stateKey(chunkedBlock: 0))
        store.setCode(key, false)
        // Other rows' disclosures fill the store and get pruned.
        for n in 0..<(ChatRowUIStateStore.flagLimit + 5) { _ = store.flag("row\(n)|trace") }
        #expect(store.count < ChatRowUIStateStore.flagLimit)
        #expect(!store.isCodeExpanded(key) { 42 })
        // Collapsed code blocks alone never grow the store without bound.
        for n in 0..<(ChatRowUIStateStore.flagLimit * 2) { store.setCode("m\(n)|code:c0", false) }
        #expect(store.count <= ChatRowUIStateStore.flagLimit)
    }

    @Test("Code and Mermaid block borders use crisp 0.5pt hairline width")
    func blockBorderHairlineMetric() {
        #expect(HCCodeBlockMetrics.borderLineWidth == 0.5)
    }
}
