import CoreGraphics
import Foundation
import HappyClawCore
import Testing
@testable import HappyClawChatUI
#if canImport(UIKit)
import HappyClawDesignSystem
import UIKit
#endif

struct HCNativeProseSegmentTests {
    @Test func mergesConsecutiveTextBlocksAndKeepsOthersApart() {
        let blocks: [MarkdownBlock] = [
            .heading(id: 0, level: 2, text: "标题"),
            .paragraph(id: 1, text: "正文"),
            .bullet(id: 2, text: "一"),
            .numbered(id: 3, index: "1", text: "二"),
            .codeBlock(id: 4, language: "swift", code: "let a = 1"),
            .paragraph(id: 5, text: "后文"),
        ]
        let segments = HCNativeProse.segments(blocks)
        #expect(segments == [
            .text(Array(blocks[0...3])),
            .block(blocks[4]),
            .text([blocks[5]]),
        ])
        #expect(segments.map(\.id) == [0, 4, 5])
    }

    @Test func inlineMathParagraphsStayNativeWhileQuotesTablesAndTasksStayBlocks() {
        let math = MarkdownBlock.paragraph(id: 0, text: "面积 $a^2$ 平方")
        #expect(MarkdownReader.containsInlineMath("面积 $a^2$ 平方"))
        #expect(HCNativeProse.isNativeText(math))
        #expect(!HCNativeProse.isNativeText(.blockquote(id: 1, text: "引用")))
        #expect(!HCNativeProse.isNativeText(.table(id: 2, headers: ["a"], rows: [["1"]])))
        #expect(!HCNativeProse.isNativeText(.task(id: 3, checked: true, text: "完成")))
        #expect(HCNativeProse.segments([math]) == [.text([math])])
    }

    @Test func emptyInputHasNoSegments() {
        #expect(HCNativeProse.segments([]).isEmpty)
    }

    @Test func streamingAndExportsKeepSwiftUIText() {
        #expect(!HCNativeProse.isEnabled(isStreaming: true, exportMode: false, chatRow: true))
        #expect(!HCNativeProse.isEnabled(isStreaming: false, exportMode: true, chatRow: true))
        #if canImport(UIKit)
        #expect(HCNativeProse.isEnabled(isStreaming: false, exportMode: false, chatRow: true) == !HCNativeProseKillSwitch.isDisabled)
        // Outside chat message rows (workspace preview, automations) text stays selectable SwiftUI text.
        #expect(!HCNativeProse.isEnabled(isStreaming: false, exportMode: false, chatRow: false))
        #else
        #expect(!HCNativeProse.isEnabled(isStreaming: false, exportMode: false, chatRow: true))
        #endif
    }

    @Test func killSwitchArgumentWinsOverStoredValue() {
        #expect(HCNativeProseKillSwitch.resolve(arguments: ["app"], stored: nil) == false)
        #expect(HCNativeProseKillSwitch.resolve(arguments: ["app"], stored: "off") == true)
        #expect(HCNativeProseKillSwitch.resolve(arguments: ["app", "--native-prose=off"], stored: nil) == true)
        #expect(HCNativeProseKillSwitch.resolve(arguments: ["app", "--native-prose=on"], stored: "off") == false)
        #expect(HCNativeProseKillSwitch.resolve(arguments: ["--native-prose=off", "--native-prose=on"], stored: nil) == false)
    }
}

#if canImport(UIKit)
@MainActor
struct HCNativeProseTextTests {
    private let style = HCNativeProseStyle(palette: HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false))

    @Test func linksUseThePrivateKeyInTheAccentColour() {
        let text = HCNativeProseText.build([.paragraph(id: 0, text: "看 [文档](https://example.com/a) 吧")], style: style)
        let range = (text.string as NSString).range(of: "文档")
        #expect(text.attribute(.hcLink, at: range.location, effectiveRange: nil) as? URL == URL(string: "https://example.com/a"))
        #expect(text.attribute(.link, at: range.location, effectiveRange: nil) == nil)
        #expect(text.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? UIColor == style.accent)
    }

    @Test func inlineCodeIsMonospacedWithoutBackground() {
        let text = HCNativeProseText.build([.paragraph(id: 0, text: "调用 `foo()` 即可")], style: style)
        let range = (text.string as NSString).range(of: "foo()")
        let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont
        #expect(font?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) == true)
        #expect(text.attribute(.backgroundColor, at: range.location, effectiveRange: nil) == nil)
    }

    @Test func boldRunsGetBoldFont() {
        let text = HCNativeProseText.build([.paragraph(id: 0, text: "这是 **重点** 内容")], style: style)
        let range = (text.string as NSString).range(of: "重点")
        let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont
        #expect(font?.fontDescriptor.symbolicTraits.contains(.traitBold) == true)
    }

    @Test func lineBreaksInsideABlockStayInItsParagraph() {
        let text = HCNativeProseText.build([.paragraph(id: 0, text: "第一行\n第二行"), .paragraph(id: 1, text: "下一段")], style: style)
        #expect(text.string == "第一行\u{2028}第二行\n下一段")
    }

    @Test func blockSpacingMatchesTheSwiftUIStackAndTheLastBlockHasNone() {
        let text = HCNativeProseText.build([.paragraph(id: 0, text: "甲"), .bullet(id: 1, text: "乙")], style: style)
        let first = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let last = text.attribute(.paragraphStyle, at: text.length - 1, effectiveRange: nil) as? NSParagraphStyle
        #expect(first?.paragraphSpacing == HCNativeProseText.blockSpacing - HCNativeProseText.bodyLineSpacing)
        #expect(last?.paragraphSpacing == 0)
        #expect(first?.lineBreakStrategy == [])
    }

    @Test func listItemsHangTheirText() {
        let text = HCNativeProseText.build([.numbered(id: 0, index: "12", text: "长长的列表项")], style: style)
        #expect(text.string.hasPrefix("12.\t"))
        let paragraph = text.attribute(.paragraphStyle, at: text.length - 1, effectiveRange: nil) as? NSParagraphStyle
        #expect((paragraph?.headIndent ?? 0) > (paragraph?.firstLineHeadIndent ?? 0))
        #expect(paragraph?.tabStops.first?.location == paragraph?.headIndent)
    }

    @Test func unparsableMarkdownFallsBackToPlainText() {
        let text = HCNativeProseText.inline("[坏链接](", font: style.body, color: style.primary, paragraph: NSParagraphStyle(), style: style)
        #expect(text.string.contains("坏链接"))
    }

    @Test func heightGrowsWhenNarrowerAndIsCachedPerWidth() {
        let blocks: [MarkdownBlock] = [.paragraph(id: 0, text: String(repeating: "滚动性能测量文本 ", count: 40))]
        let text = HCNativeProseText.build(blocks, style: style)
        let key = HCNativeProseLayout.key(blocks, style: style) + "|test-\(UUID())"
        let wide = HCNativeProseLayout.height(of: text, key: key, width: 600)
        let narrow = HCNativeProseLayout.height(of: text, key: key, width: 300)
        #expect(narrow > wide)
        #expect(HCNativeProseLayout.height(of: text, key: key, width: 300) == narrow)
        #expect(HCNativeProseLayout.height(of: text, key: key, width: 0) == 0)
        #expect(HCNativeProseLayout.height(of: text, key: key, width: .infinity) == 0)
    }

    @Test func layoutKeyChangesWithTextAndFont() {
        let a = HCNativeProseLayout.key([.paragraph(id: 0, text: "甲")], style: style)
        let b = HCNativeProseLayout.key([.paragraph(id: 0, text: "乙")], style: style)
        let large = HCNativeProseStyle(palette: HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false, textSize: .large))
        #expect(a != b)
        #expect(a != HCNativeProseLayout.key([.paragraph(id: 0, text: "甲")], style: large))
    }

    @Test func tappingALinkFindsItsURLAndTextElsewhereFindsNothing() {
        let text = HCNativeProseText.build([.paragraph(id: 0, text: "[链接](https://example.com/x) 后面是普通文字")], style: style)
        let tester = HCNativeProseHitTester(text: text)
        #expect(tester.link(at: CGPoint(x: 8, y: 8), width: 320) == URL(string: "https://example.com/x"))
        #expect(tester.link(at: CGPoint(x: 300, y: 8), width: 320) == nil)
        #expect(tester.link(at: CGPoint(x: 8, y: 500), width: 320) == nil)
    }

    @Test func codeKeepsHighlightColoursAndPlainCodeUsesTheTextColour() {
        var shown = AttributedString("let a = 1")
        if let range = shown.range(of: "let") { shown[range].foregroundColor = .purple }
        let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let highlighted = HCNativeCode.text(shown, code: "let a = 1", font: font, color: .label)
        #expect(highlighted.string == "let a = 1")
        #expect(highlighted.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor != .label)
        #expect(highlighted.attribute(.foregroundColor, at: 5, effectiveRange: nil) as? UIColor == .label)
        let plain = HCNativeCode.text(nil, code: "x\ny", font: font, color: .label)
        #expect(plain.string == "x\ny")
        #expect(HCNativeCode.key(code: "x", highlighted: true, font: font) != HCNativeCode.key(code: "x", highlighted: false, font: font))
    }

    @Test func tableColumnsHaveAMinimumWidthAndShortRowsStayShort() {
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
        let layout = HCNativeTableLayout(headers: ["指标", "一个非常非常长的表头文字"], rows: [["a"], ["b", "c"]], palette: palette, style: HCNativeProseStyle.shared(palette, dynamicTypeSize: .large))
        #expect(layout.cells.count == 3)
        #expect(layout.cells[1].count == 1)
        #expect(layout.columnWidths[0] == HCNativeTableLayout.minimumColumnWidth)
        #expect(layout.columnWidths[1] > HCNativeTableLayout.minimumColumnWidth)
        #expect(layout.rowHeights.count == 3)
        #expect(layout.size.width == layout.columnWidths.reduce(0, +))
    }

    @Test func tableWaterLevelFillsWideColumnInsteadOf260ptCap() {
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
        let style = HCNativeProseStyle.shared(palette, dynamicTypeSize: .large)
        let longDescription = String(repeating: "宽屏表格水位法自动填充长列说明文本，避免右侧大片空白。", count: 4)
        let layout = HCNativeTableLayout(
            headers: ["ID", "模块", "详细说明"],
            rows: [["1", "HappyClawCore", longDescription]],
            palette: palette,
            style: style,
            availableWidth: 760
        )
        #expect(layout.columnWidths.count == 3)
        #expect(layout.columnWidths[0] == HCNativeTableLayout.minimumColumnWidth)
        #expect(layout.columnWidths[2] > HCNativeTableLayout.maximumColumnWidth)
        #expect(layout.size.width == 760)
    }

    @Test func emptyTableHasHeaderOnly() {
        let palette = HappyClawPalette(scheme: .orange, isDark: true, useAnthropicSerif: true)
        let layout = HCNativeTableLayout(headers: [], rows: [], palette: palette, style: HCNativeProseStyle.shared(palette, dynamicTypeSize: .large))
        #expect(layout.cells.count == 1)
        #expect(layout.size.width == 0)
    }

    @Test func viewExposesItsTextToAccessibilityAndLinkTrait() {
        let view = HCNativeProseUIView()
        view.text = HCNativeProseText.build([.paragraph(id: 0, text: "一\n二 [链接](https://example.com)")], style: style)
        #expect(view.accessibilityLabel == "一\n二 链接")
        #expect(view.accessibilityTraits.contains(.link))
        view.text = HCNativeProseText.build([.paragraph(id: 0, text: "无链接")], style: style)
        #expect(!view.accessibilityTraits.contains(.link))
    }

    @Test func sharedStyleIsReusedForTheSamePalette() {
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
        #expect(HCNativeProseStyle.shared(palette, dynamicTypeSize: .large) == HCNativeProseStyle.shared(palette, dynamicTypeSize: .large))
        let dark = HappyClawPalette(scheme: .orange, isDark: true, useAnthropicSerif: false)
        #expect(HCNativeProseStyle.shared(dark, dynamicTypeSize: .large).primary != HCNativeProseStyle.shared(palette, dynamicTypeSize: .large).primary)
    }

    @Test func dynamicTypeSizeChangesFontsAndTheLayoutKey() {
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
        let large = HCNativeProseStyle.shared(palette, dynamicTypeSize: .large)
        let huge = HCNativeProseStyle.shared(palette, dynamicTypeSize: .xxxLarge)
        #expect(huge.body.pointSize > large.body.pointSize)
        #expect(huge.layoutKey != large.layoutKey)
        #expect(huge != large)
    }

    @Test func tapsMatchDrawnLinesAfterHeadingsListsAndLineBreaks() {
        // Hit testing (TextKit) and drawing (string drawing) must agree on where a link is,
        // including after a heading's spacing, a list's hanging indent and an in-block line break.
        let blocks: [MarkdownBlock] = [
            .heading(id: 0, level: 1, text: "标题"),
            .bullet(id: 1, text: "第一行\n[第二行链接](https://example.com/b)"),
        ]
        let text = HCNativeProseText.build(blocks, style: style)
        let width: CGFloat = 320
        let range = (text.string as NSString).range(of: "第二行链接")
        let before = text.attributedSubstring(from: NSRange(location: 0, length: range.location + 1))
        let drawnBottom = before.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
        ).height
        let lineHeight = style.body.lineHeight
        let tester = HCNativeProseHitTester(text: text)
        // Middle of the drawn line that holds the link, past the bullet's hanging indent.
        let point = CGPoint(x: 40, y: drawnBottom - lineHeight / 2)
        #expect(tester.link(at: point, width: width) == URL(string: "https://example.com/b"))
        #expect(tester.link(at: CGPoint(x: 40, y: drawnBottom - lineHeight * 1.8), width: width) == nil)
    }

    @Test func longPressHitCarriesTheLinkWords() {
        let text = HCNativeProseText.build([.paragraph(id: 0, text: "[苹果官网](https://evil.example) 之后")], style: style)
        let hit = HCNativeProseHitTester(text: text).hit(at: CGPoint(x: 8, y: 8), width: 320)
        #expect(hit?.url == URL(string: "https://evil.example"))
        #expect(hit?.words == "苹果官网")
    }

    @Test func tableCellsKeepTappableLinks() {
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
        let style = HCNativeProseStyle.shared(palette, dynamicTypeSize: .large)
        let layout = HCNativeTableLayout(headers: ["a"], rows: [["[x](https://example.com)"]], palette: palette, style: style)
        let cell = layout.cells[1][0]
        #expect(cell.attribute(.hcLink, at: 0, effectiveRange: nil) as? URL == URL(string: "https://example.com"))
        #expect(cell.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor == style.accent)
    }

    @Test func nestedListsIndentByDepth() {
        let md = "- 一层\n  - 二层\n    - 三层"
        let blocks = MarkdownReader.parse(md, cacheResult: false)
        let depths = MarkdownReader.listDepths(md)
        #expect(depths[0] == 0)
        #expect(depths[1] == 1)
        #expect(depths[2] == 2)
        let text = HCNativeProseText.build(blocks, listDepths: depths, style: style)
        let ns = text.string as NSString
        let r0 = ns.range(of: "一层")
        let r1 = ns.range(of: "二层")
        let r2 = ns.range(of: "三层")
        let p0 = text.attribute(.paragraphStyle, at: r0.location, effectiveRange: nil) as? NSParagraphStyle
        let p1 = text.attribute(.paragraphStyle, at: r1.location, effectiveRange: nil) as? NSParagraphStyle
        let p2 = text.attribute(.paragraphStyle, at: r2.location, effectiveRange: nil) as? NSParagraphStyle
        #expect((p1?.firstLineHeadIndent ?? 0) > (p0?.firstLineHeadIndent ?? 0))
        #expect((p2?.firstLineHeadIndent ?? 0) > (p1?.firstLineHeadIndent ?? 0))
    }

    @Test func workspaceFileLinkLongPressOffersPreviewNotUnsafeWarning() throws {
        let wsURL = try #require(URL(string: "README.md"))
        let menu = HCLinkPressMenu.buildMenu(url: wsURL, words: "README", workspaceRoot: nil, open: nil, onShare: {})
        let titles = menu.children.compactMap { ($0 as? UIAction)?.title }
        #expect(titles == ["预览文件", "复制路径"])
        #expect(HCLinkPressMenu.allowsOpen(url: wsURL, workspaceRoot: nil) == true)
    }

    @Test func plainURLsAreLinkedOutsideInlineCode() {
        let text = HCNativeProseText.build(
            [.paragraph(id: 0, text: "见 https://example.com/plain 与 `https://code.example` 以及 main.swift")],
            style: style
        )
        let links = HCNativeLinks.all(in: text)
        #expect(links.count == 1)
        #expect(links.first?.url == URL(string: "https://example.com/plain"))
        #expect(links.first?.title == "https://example.com/plain")
    }

    @Test func contextMenuInteractionOnlyClaimsLinkHits() {
        let view = HCNativeProseUIView(frame: CGRect(x: 0, y: 0, width: 320, height: 60))
        view.text = HCNativeProseText.build([.paragraph(id: 0, text: "[苹果官网](https://evil.example) 后面是很长的普通正文内容")], style: style)
        let interaction = view.interactions.compactMap { $0 as? UIContextMenuInteraction }.first
        #expect(interaction != nil)
        if let interaction {
            let linkConfig = view.contextMenuInteraction(interaction, configurationForMenuAtLocation: CGPoint(x: 12, y: 10))
            #expect(linkConfig != nil)
            let plainConfig = view.contextMenuInteraction(interaction, configurationForMenuAtLocation: CGPoint(x: 220, y: 10))
            #expect(plainConfig == nil)
        }
    }

    @Test func hitTesterHandlesEmptyAndTrailingLineSeparatorSafely() {
        let emptyTester = HCNativeProseHitTester(text: NSAttributedString(string: ""))
        #expect(emptyTester.hit(at: CGPoint(x: 0, y: 0), width: 320) == nil)

        let trailingSep = NSAttributedString(string: "文本\u{2028}", attributes: [.font: style.body])
        let sepTester = HCNativeProseHitTester(text: trailingSep)
        // Clamped edge point just below the line must not trap on NSLayoutManager glyph range lookup
        #expect(sepTester.hit(at: CGPoint(x: 318, y: 24), width: 320) == nil)
    }

    @Test func linkPressMenuRespectsSecurityPolicy() throws {
        let refusedURL = try #require(URL(string: "file:///etc/passwd"))
        let refusedMenu = HCLinkPressMenu.buildMenu(url: refusedURL, words: "下载", open: nil, onShare: {})
        let refusedTitles = refusedMenu.children.compactMap { ($0 as? UIAction)?.title }
        #expect(refusedTitles == ["复制链接"])

        let mailURL = try #require(URL(string: "mailto:hi@example.com"))
        let mailMenu = HCLinkPressMenu.buildMenu(url: mailURL, words: "发邮件", open: nil, onShare: {})
        let mailTitles = mailMenu.children.compactMap { ($0 as? UIAction)?.title }
        #expect(mailTitles == ["打开", "复制链接", "分享"])

        let spoofURL = try #require(URL(string: "https://evil.example"))
        let spoofTitle = HCLinkPressMenu.menuTitle(url: spoofURL, words: "github.com")
        #expect(spoofTitle.contains("github.com"))
        #expect(spoofTitle.contains("evil.example"))
    }

    @Test func contextMenuShareFiresRegardlessOfWillEndOrder() throws {
        let view = HCNativeProseUIView(frame: CGRect(x: 0, y: 0, width: 320, height: 60))
        view.text = HCNativeProseText.build([.paragraph(id: 0, text: "[示例](https://example.com/share)")], style: style)
        let interaction = try #require(view.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        let url = try #require(URL(string: "https://example.com/share"))

        var presented: [URL] = []
        view.presentShare = { target, _, _ in presented.append(target) }

        // Order A: UIAction runs BEFORE willEndFor
        let configA = try #require(view.contextMenuInteraction(interaction, configurationForMenuAtLocation: CGPoint(x: 12, y: 10)))
        view.requestShareFromContextMenu(url: url, at: CGPoint(x: 12, y: 10))
        #expect(presented.isEmpty)
        view.contextMenuInteraction(interaction, willEndFor: configA, animator: nil)
        #expect(presented == [url])

        // Order B: UIKit fires willEndFor BEFORE UIAction handler runs (standard iOS 14+ order)
        presented.removeAll()
        let configB = try #require(view.contextMenuInteraction(interaction, configurationForMenuAtLocation: CGPoint(x: 12, y: 10)))
        view.contextMenuInteraction(interaction, willEndFor: configB, animator: nil)
        #expect(presented.isEmpty)
        view.requestShareFromContextMenu(url: url, at: CGPoint(x: 12, y: 10))
        #expect(presented == [url])
    }

    @Test func proseAndTableFallbackToTouchAnchoredMessageMenuWithoutStealingLinks() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let view = HCNativeProseUIView(frame: CGRect(x: 0, y: 0, width: 320, height: 60))
        view.text = HCNativeProseText.build(
            [.paragraph(id: 0, text: "[碰撞](io.happyclaw.chat.messageMenu) 后面是普通正文内容")],
            style: style
        )
        let interaction = try #require(view.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        view.messageMenuProvider = ChatMessageContextMenuProvider { _ in
            UIMenu(title: "", children: [UIAction(title: "复制全文") { _ in }])
        }

        // Off-window anchor preview must safely return nil instead of trapping UIKit.
        let offWindowAnchor = UIView(frame: .zero)
        #expect(ChatMessageContextMenuProvider.targetedTouchAnchorPreview(
            in: view, anchorView: offWindowAnchor, at: CGPoint(x: 50, y: 20)
        ) == nil)

        window.addSubview(view)
        defer { view.removeFromSuperview() }

        // Even if a link's URL literally equals `messageMenuIdentifier`, hitting the link must NOT
        // use the touch-anchor preview (it keeps UIKit's link preview).
        let linkConfig = try #require(view.contextMenuInteraction(interaction, configurationForMenuAtLocation: CGPoint(x: 10, y: 10)))
        #expect(view.contextMenuInteraction(
            interaction,
            configuration: linkConfig,
            highlightPreviewForItemWithIdentifier: linkConfig.identifier
        ) == nil)
        view.contextMenuInteraction(interaction, willEndFor: linkConfig, animator: nil)

        // Long-pressing plain prose opens the message menu and returns a 1×1 transparent touch anchor.
        let prosePoint = CGPoint(x: 240, y: 10)
        let msgConfig = try #require(view.contextMenuInteraction(interaction, configurationForMenuAtLocation: prosePoint))
        #expect((msgConfig.identifier as? String) == ChatMessageContextMenuProvider.messageMenuIdentifier)
        let highlightPreview = try #require(view.contextMenuInteraction(
            interaction,
            configuration: msgConfig,
            highlightPreviewForItemWithIdentifier: msgConfig.identifier
        ))
        #expect(highlightPreview.view.frame.size == CGSize(width: 1, height: 1))
        #expect(highlightPreview.view.isOpaque == false)
        let dismissPreview = try #require(view.contextMenuInteraction(
            interaction,
            configuration: msgConfig,
            dismissalPreviewForItemWithIdentifier: msgConfig.identifier
        ))
        #expect(dismissPreview.view === highlightPreview.view)

        // Out-of-bounds touch coordinates clamp inside container bounds.
        let clampedPreview = try #require(ChatMessageContextMenuProvider.targetedTouchAnchorPreview(
            in: view, anchorView: UIView(frame: .zero), at: CGPoint(x: 999, y: -50)
        ))
        #expect(clampedPreview.view.frame == CGRect(x: 319, y: 0, width: 1, height: 1))
        clampedPreview.view.removeFromSuperview()

        // Message-menu share action defers until `willEndFor` finishes, preventing presentation collisions.
        var sharedURLs: [URL] = []
        view.presentShare = { url, _, _ in sharedURLs.append(url) }
        let testURL = try #require(URL(string: "https://example.com/msg-share"))
        view.requestShareFromContextMenu(url: testURL, at: prosePoint)
        #expect(sharedURLs.isEmpty)
        view.contextMenuInteraction(interaction, willEndFor: msgConfig, animator: nil)
        #expect(sharedURLs == [testURL])

        // Native table view shares the exact same link-first + message-menu fallback & share deferral.
        let tableView = HCNativeTableUIView(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
        tableView.layout = HCNativeTableLayout(
            headers: ["名称", "地址"],
            rows: [["示例", "[官网](https://example.com/tab)"]],
            palette: palette,
            style: style
        )
        window.addSubview(tableView)
        defer { tableView.removeFromSuperview() }
        let tableInteraction = try #require(tableView.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        tableView.messageMenuProvider = ChatMessageContextMenuProvider { _ in
            UIMenu(title: "", children: [UIAction(title: "复制全文") { _ in }])
        }
        var tableSharedURLs: [URL] = []
        tableView.presentShare = { url, _, _ in tableSharedURLs.append(url) }
        let tableMsgConfig = try #require(tableView.contextMenuInteraction(tableInteraction, configurationForMenuAtLocation: CGPoint(x: 12, y: 12)))
        #expect((tableMsgConfig.identifier as? String) == ChatMessageContextMenuProvider.messageMenuIdentifier)
        #expect(tableView.contextMenuInteraction(
            tableInteraction,
            configuration: tableMsgConfig,
            highlightPreviewForItemWithIdentifier: tableMsgConfig.identifier
        ) != nil)
        // Order A: share requested before willEndFor
        tableView.requestShareFromContextMenu(url: testURL, at: CGPoint(x: 12, y: 12))
        #expect(tableSharedURLs.isEmpty)
        tableView.contextMenuInteraction(tableInteraction, willEndFor: tableMsgConfig, animator: nil)
        #expect(tableSharedURLs == [testURL])
        // Order B: willEndFor fires before action handler runs
        tableSharedURLs.removeAll()
        let tableMsgConfig2 = try #require(tableView.contextMenuInteraction(tableInteraction, configurationForMenuAtLocation: CGPoint(x: 12, y: 12)))
        tableView.contextMenuInteraction(tableInteraction, willEndFor: tableMsgConfig2, animator: nil)
        #expect(tableSharedURLs.isEmpty)
        tableView.requestShareFromContextMenu(url: testURL, at: CGPoint(x: 12, y: 12))
        #expect(tableSharedURLs == [testURL])
    }

    @Test func buildMessageMenuPopulatesSectionsLinksFilesAndDeleteState() throws {
        let menu = ChatMessageContextMenuProvider.buildMessageMenu(
            content: "查看 https://github.com/flipped0119/happyclaw-apple/pull/285 和 `src/index.ts`",
            canDelete: true,
            deleteBusy: true,
            onShareCard: {},
            onCopyAll: {},
            onSelectText: {},
            onQuote: {},
            onOpenLinkInApp: { _ in },
            onOpenLinkOutside: { _ in },
            onCopyLink: { _ in },
            onShareLink: { _ in },
            onPreviewFile: { _ in },
            onDelete: {}
        )
        let topActions = menu.children.compactMap { ($0 as? UIAction)?.title }
        #expect(topActions == ["分享回复", "复制全文", "自由选择文本", "引用并追问"])

        let inlineMenus = menu.children.compactMap { $0 as? UIMenu }
        let linkSection = try #require(inlineMenus.first(where: { $0.title == "链接" }))
        let firstLinkMenu = try #require(linkSection.children.first as? UIMenu)
        #expect(firstLinkMenu.title == "github.com/…/pull/285")
        let linkActionTitles = firstLinkMenu.children.compactMap { ($0 as? UIAction)?.title }
        #expect(linkActionTitles == ["打开", "在浏览器中打开", "复制链接", "分享链接"])

        let fileSection = try #require(inlineMenus.first(where: { $0.title == "文件" }))
        #expect(fileSection.children.compactMap { ($0 as? UIAction)?.title } == ["src/index.ts"])

        let deleteSection = try #require(inlineMenus.last)
        let deleteAction = try #require(deleteSection.children.first as? UIAction)
        #expect(deleteAction.title == "删除消息")
        #expect(deleteAction.attributes.contains(.destructive))
        #expect(deleteAction.attributes.contains(.disabled))
    }

    @Test func inlineCodeUnifiedLayoutAlignsPillsAcrossMultilineCJKIdentifiersWithoutLineSpacingBloat() {
        let md = """
        - 收据月报导出页 `ReceiptMonthlyPDFExportSheet` 按需分页生成并同步补齐 `#469`。
        - 账单解析 `UtilityStructuredExtractor` 与 `PicksSyncDestinationPolicy` 修复 `#475` 与 `#477` 在多行中英混排下底块漂移。
        """
        let blocks = MarkdownReader.parse(md, cacheResult: false)
        let depths = MarkdownReader.listDepths(md)
        let text = HCNativeProseText.build(blocks, listDepths: depths, style: style, cacheResult: false)
        let width: CGFloat = 340
        let layout = HCNativeInlineCodeLayout(text: text, width: width)
        #expect(HCNativeProseLayout.measure(text, width: width) == layout.height)
        #expect(layout.spanMetrics.count >= 5)
        for metric in layout.spanMetrics {
            #expect(abs(metric.pillRect.midY - metric.glyphBounds.midY) <= 1.0)
            #expect(metric.pillRect.height <= metric.fontLineHeight + 4.0)
            #expect(metric.pillRect.maxY <= layout.height)
        }
    }
}
#endif
