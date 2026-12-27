import CoreGraphics
import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures
#if canImport(UIKit)
import HappyClawDesignSystem
#endif

@Suite("Markdown table layout & width cache guards")
@MainActor
struct MarkdownTableLayoutGuardTests {
    @Test("CodeScroll.report ignores zero, negative, NaN, and infinite widths without poisoning contentWidth")
    func codeScrollIgnoresNonPositiveWidths() {
        let store = ChatRowUIStateStore()
        let scroll = store.codeScroll("msg-1|code:0")

        scroll.report(width: 420, chunk: 0)
        #expect(scroll.contentWidth == 420)

        // Transient zero/invalid geometry reports must not overwrite cached chunk width.
        scroll.report(width: 0, chunk: 0)
        scroll.report(width: -10, chunk: 0)
        scroll.report(width: .nan, chunk: 0)
        scroll.report(width: .infinity, chunk: 0)
        #expect(scroll.contentWidth == 420)
        #expect(scroll.widths[0] == 420)

        // Genuine resize still updates contentWidth.
        scroll.report(width: 560, chunk: 1)
        #expect(scroll.contentWidth == 560)
    }

    @Test("WorkItemsStore caches cleaned Markdown presentations on item updates outside SwiftUI body")
    func workItemsStorePrecomputesCleanPresentations() {
        let store = WorkItemsStore()
        let item = WorkItem(
            id: "wi-md-1",
            title: "任务",
            status: "open",
            summary: "**完成** `build` 并见 [报告](https://example.com/r)",
            workspaceJid: "web:w",
            stage: "working"
        )
        store.merge(item)
        #expect(store.presentationsByID[item.id]?.previewText == "完成 build 并见 报告")
        #expect(store.presentation(for: item).previewText == "完成 build 并见 报告")

        // A modified WorkItem sharing the same id must not receive a stale cached presentation.
        let updated = WorkItem(
            id: "wi-md-1",
            title: "任务",
            status: "open",
            summary: "旧摘要",
            workspaceJid: "web:w",
            stage: "answer",
            attention: "**需要确认** `prod`"
        )
        let freshPresentation = store.presentation(for: updated)
        #expect(freshPresentation.visualState == .needsHuman)
        #expect(freshPresentation.previewText == "需要确认 prod")
    }

    #if canImport(UIKit)
    @Test("HCNativeTableLayout with empty headers/rows never collapses to 0-1pt via HCMarkdownTablePolicy")
    func nativeTableEmptyColumnsNeverCollapseToZeroWidth() {
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
        let style = HCNativeProseStyle(palette: palette)
        let emptyLayout = HCNativeTableLayout(headers: [], rows: [], palette: palette, style: style)
        #expect(emptyLayout.columnWidths.isEmpty)

        let resolved = HCMarkdownTablePolicy.resolvedSize(
            columnWidths: emptyLayout.columnWidths,
            rowHeights: emptyLayout.rowHeights,
            proposedWidth: 320,
            minimumFallbackWidth: HCNativeTableLayout.minimumColumnWidth
        )
        #expect(resolved.width == 320)
        #expect(resolved.height > 0)

        let pipeLessLayout = HCNativeTableLayout(
            headers: ["Component", "Owner"],
            rows: [["Parser", "Core"]],
            palette: palette,
            style: style
        )
        #expect(pipeLessLayout.hasHeader)
        #expect(pipeLessLayout.columnWidths.count == 2)
        #expect(pipeLessLayout.size.width >= HCNativeTableLayout.minimumColumnWidth * 2)
        #expect(pipeLessLayout.size.height > 0)

        // Headerless data rows omit the phantom header row while preserving full column width.
        let headerlessLayout = HCNativeTableLayout(
            headers: [],
            rows: [["A", "B"], ["C", "D"]],
            palette: palette,
            style: style
        )
        #expect(!headerlessLayout.hasHeader)
        #expect(headerlessLayout.cells.count == 2)
        #expect(headerlessLayout.columnWidths.count == 2)
        #expect(headerlessLayout.size.width >= HCNativeTableLayout.minimumColumnWidth * 2)
    }
    #endif
}
