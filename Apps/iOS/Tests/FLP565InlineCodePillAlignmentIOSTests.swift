#if canImport(UIKit)
import CoreGraphics
import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import Testing
import UIKit

@MainActor
struct FLP565InlineCodePillAlignmentIOSTests {
    private static let mixedCJKListMarkdown = """
    本次版本已完成以下核心修复与同步：

    - 收据月报导出页 `ReceiptMonthlyPDFExportSheet` 改为按需分页生成，避免长账单在窄屏折叠外屏触发内存峰值，并同步补齐 `#469` 的 PDF 文件名净化与空态兜底。
    - 账单解析管线 `UtilityStructuredExtractor` 与推荐同步策略 `PicksSyncDestinationPolicy` 统一走单趟线性解析，修复中英混排多行标识符在 `#475`、`#476`、`#477` 回归场景下出现的行高累加偏差。
    - 列表缩进与软换行段落保留 `HCNativeInlineCodeLayout` 单引擎测量与绘制，点击 [查看验证记录](https://example.com/flp-565) 可直接核对末行下伸字符 `gypq_tail`。
    """

    private func makeStyle(isDark: Bool, category: UIContentSizeCategory = .large) -> HCNativeProseStyle {
        let palette = HappyClawPalette(scheme: .orange, isDark: isDark, useAnthropicSerif: false)
        return HCNativeProseStyle(palette: palette, category: category)
    }

    /// Renders `text` with opaque white foreground on a transparent canvas (pills omitted) so we can
    /// inspect the exact rendered ink pixels inside each pill rect and verify zero visual drift.
    private func renderGlyphInkMask(text: NSAttributedString, width: CGFloat, height: CGFloat, scale: CGFloat = 2.0) -> CGImage? {
        let whiteText = NSMutableAttributedString(attributedString: text)
        let full = NSRange(location: 0, length: whiteText.length)
        whiteText.addAttribute(.foregroundColor, value: UIColor.white, range: full)
        whiteText.removeAttribute(.hcInlineCode, range: full)
        let layout = HCNativeInlineCodeLayout(text: whiteText, width: width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { ctx in
            layout.draw(in: ctx.cgContext, at: .zero)
        }
        return image.cgImage
    }

    /// Computes alpha-weighted ink coverage count, max/mean alpha, vertical centroid, and bottom-most
    /// ink Y (in logical points) inside `rect`.
    private func inkStats(in cgImage: CGImage, rect: CGRect, scale: CGFloat) -> (pixelCount: Int, maxAlpha: UInt8, meanAlpha: Double, centroidY: CGFloat, maxInkY: CGFloat) {
        let imgW = cgImage.width
        let imgH = cgImage.height
        guard imgW > 0, imgH > 0 else { return (0, 0, 0, 0, 0) }
        var bytes = [UInt8](repeating: 0, count: imgW * imgH * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &bytes,
            width: imgW,
            height: imgH,
            bitsPerComponent: 8,
            bytesPerRow: imgW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (0, 0, 0, 0, 0)
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: imgW, height: imgH))

        let minPX = max(0, Int(floor(rect.minX * scale)))
        let maxPX = min(imgW - 1, Int(ceil(rect.maxX * scale)) - 1)
        let minPY = max(0, Int(floor(rect.minY * scale)))
        let maxPY = min(imgH - 1, Int(ceil(rect.maxY * scale)) - 1)
        guard minPX <= maxPX, minPY <= maxPY else { return (0, 0, 0, 0, 0) }

        var count = 0
        var maxAlpha: UInt8 = 0
        var weightedY: Double = 0
        var totalAlpha: Double = 0
        var maxPYHit = 0
        for py in minPY...maxPY {
            let rowOffset = py * imgW * 4
            for px in minPX...maxPX {
                let alpha = bytes[rowOffset + px * 4 + 3]
                if alpha > 24 {
                    count += 1
                    if alpha > maxAlpha { maxAlpha = alpha }
                    let w = Double(alpha)
                    weightedY += (Double(py) + 0.5) * w
                    totalAlpha += w
                    if py > maxPYHit { maxPYHit = py }
                }
            }
        }
        guard count > 0, totalAlpha > 0 else { return (0, maxAlpha, 0, 0, 0) }
        let centroidY = CGFloat((weightedY / totalAlpha) / Double(scale))
        let maxInkY = CGFloat(Double(maxPYHit + 1) / Double(scale))
        return (count, maxAlpha, totalAlpha / Double(count), centroidY, maxInkY)
    }

    @Test func cjkMixedLongIdentifierListPillsAlignWithDrawnGlyphsWithoutDrift() throws {
        let blocks = MarkdownReader.parse(Self.mixedCJKListMarkdown, cacheResult: false)
        let depths = MarkdownReader.listDepths(Self.mixedCJKListMarkdown)

        for (isDark, width, category) in [
            (true, CGFloat(340), UIContentSizeCategory.large),
            (false, CGFloat(340), UIContentSizeCategory.large),
            (true, CGFloat(402), UIContentSizeCategory.large),
            (true, CGFloat(340), UIContentSizeCategory.extraExtraLarge),
        ] {
            let style = makeStyle(isDark: isDark, category: category)
            let text = HCNativeProseText.build(blocks, listDepths: depths, style: style, cacheResult: false)
            #expect(HCNativeInlineCodeBackgroundRenderer.containsInlineCode(in: text))

            let layout = HCNativeInlineCodeLayout(text: text, width: width)
            let measuredHeight = HCNativeProseLayout.measure(text, width: width)
            #expect(measuredHeight == layout.height)
            #expect(layout.spanMetrics.count >= 8)

            // Must actually span many lines (reproducing the 8-10+ line drift scenario).
            let distinctBaselines = Set(layout.spanMetrics.map { Int($0.baselineY.rounded()) })
            #expect(distinctBaselines.count >= 4)

            // Verify every pill aligns tightly with its glyph bounds and excludes lineSpacing bloat.
            for metric in layout.spanMetrics {
                let midYDrift = abs(metric.pillRect.midY - metric.glyphBounds.midY)
                #expect(midYDrift <= 1.0, "Pill midY drifted by \(midYDrift)pt at width \(width)")
                #expect(
                    metric.pillRect.height <= metric.fontLineHeight + 4.0,
                    "Pill height \(metric.pillRect.height) exceeded fontLineHeight+4 (\(metric.fontLineHeight + 4.0))"
                )
                #expect(metric.pillRect.minY >= 0)
                #expect(metric.pillRect.maxY <= measuredHeight)
                #expect(metric.pillRect.minX >= 0)
                #expect(metric.pillRect.maxX <= width + 0.01)
            }

            // Consecutive lines of pills must never stick together vertically.
            var groupedByBaseline: [Int: [HCNativeInlineCodeLayout.GlyphSpanMetrics]] = [:]
            for metric in layout.spanMetrics {
                let key = Int(metric.baselineY.rounded())
                groupedByBaseline[key, default: []].append(metric)
            }
            let lineBands: [(minY: CGFloat, maxY: CGFloat)] = groupedByBaseline.values
                .compactMap { group in
                    guard let minY = group.map(\.pillRect.minY).min(),
                          let maxY = group.map(\.pillRect.maxY).max() else { return nil }
                    return (minY: minY, maxY: maxY)
                }
                .sorted { $0.minY < $1.minY }
            for i in 1..<lineBands.count {
                let prevMaxY = lineBands[i - 1].maxY
                let nextMinY = lineBands[i].minY
                #expect(
                    nextMinY > prevMaxY,
                    "Adjacent pill lines overlapped: prevMaxY=\(prevMaxY), nextMinY=\(nextMinY)"
                )
            }

            // Pixel-level check: render onto an oversized canvas (+48pt extra transparent space below
            // `measuredHeight`) so any unmeasured bottom descender overflow would be detected past `measuredHeight`.
            let extraCanvasHeight = measuredHeight + 48
            let inkImage = try #require(renderGlyphInkMask(text: text, width: width, height: extraCanvasHeight))
            for metric in layout.spanMetrics {
                let stats = inkStats(in: inkImage, rect: metric.pillRect, scale: 2.0)
                let rectDesc = metric.pillRect.debugDescription
                #expect(stats.pixelCount > 20, "Orphaned pill with no glyph ink at \(rectDesc)")
                // Rendered ink centroid sits within the pill's interior (accounting for cap-height vs descender bias).
                #expect(stats.centroidY >= metric.pillRect.minY && stats.centroidY <= metric.pillRect.maxY)
                #expect(abs(stats.centroidY - metric.pillRect.midY) <= 3.5)
            }
            let fullStats = inkStats(in: inkImage, rect: CGRect(x: 0, y: 0, width: width, height: extraCanvasHeight), scale: 2.0)
            #expect(fullStats.maxInkY > 0)
            #expect(fullStats.maxInkY <= measuredHeight + 0.5)

            // Verify HCNativeProseUIView draws the unified layout cleanly without crashing.
            let view = HCNativeProseUIView(frame: CGRect(x: 0, y: 0, width: width, height: measuredHeight))
            view.text = text
            let renderer = UIGraphicsImageRenderer(size: view.bounds.size)
            let viewImg = renderer.image { ctx in
                view.draw(view.bounds)
                _ = ctx
            }
            #expect(viewImg.size.height == measuredHeight)
        }
    }

    @Test func inlineCodeMixedWithInlineKaTeXAttachmentAndLinkHitTesting() throws {
        let style = makeStyle(isDark: true)
        let width: CGFloat = 340

        // Construct an inline KaTeX-style tall attachment (height 32pt, baseline 10pt from bottom)
        // on the same line as inline code and a trailing Markdown link.
        let formulaSize = CGSize(width: 44, height: 32)
        let formulaImg = UIGraphicsImageRenderer(size: formulaSize).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: formulaSize))
        }
        let cgFormula = try #require(formulaImg.cgImage)
        let renderedFormula = HCKaTeXRenderedFormula(
            cgImage: cgFormula,
            logicalSize: formulaSize,
            scale: 2.0,
            baselineFromBottom: 10,
            preservesOriginalColors: false
        )

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = HCNativeProseText.bodyLineSpacing
        paragraph.lineBreakStrategy = []

        let combined = NSMutableAttributedString()
        combined.append(HCNativeProseText.inline(
            "公式前先看 `UtilityStructuredExtractor` 与 ",
            font: style.body,
            color: style.primary,
            paragraph: paragraph,
            style: style,
            cacheResult: false
        ))
        combined.append(HCNativeProseMathSupport.attachmentString(
            for: renderedFormula,
            spokenFallback: "a / b",
            attributes: [.font: style.body, .foregroundColor: style.primary, .paragraphStyle: paragraph]
        ))
        combined.append(HCNativeProseText.inline(
            " 同行代码 `#475` 随后换到下一行点击 [查看详情](https://example.com/details) 完成核对。",
            font: style.body,
            color: style.primary,
            paragraph: paragraph,
            style: style,
            cacheResult: false
        ))

        let layout = HCNativeInlineCodeLayout(text: combined, width: width)
        let measuredHeight = HCNativeProseLayout.measure(combined, width: width)
        #expect(measuredHeight == layout.height)
        #expect(layout.spanMetrics.count >= 2)

        // Even on a line stretched vertically by a 32pt KaTeX formula, the `#475` inline code pill
        // must stay tight to the monospaced font height and centered on the text baseline.
        for metric in layout.spanMetrics {
            #expect(abs(metric.pillRect.midY - metric.glyphBounds.midY) <= 1.0)
            #expect(metric.pillRect.height <= metric.fontLineHeight + 4.0)
            #expect(metric.pillRect.maxY <= measuredHeight)
        }

        // Link hit testing must match the unified TextKit layout after the tall KaTeX attachment and inline code.
        let nsString = combined.string as NSString
        let linkRange = nsString.range(of: "查看详情")
        #expect(linkRange.location != NSNotFound)

        let probeStorage = NSTextStorage(attributedString: combined)
        let probeManager = NSLayoutManager()
        let probeContainer = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        probeContainer.lineFragmentPadding = 0
        probeManager.usesFontLeading = true
        probeManager.addTextContainer(probeContainer)
        probeStorage.addLayoutManager(probeManager)
        probeManager.ensureLayout(for: probeContainer)
        let linkGlyphRange = probeManager.glyphRange(forCharacterRange: linkRange, actualCharacterRange: nil)
        #expect(linkGlyphRange.location != NSNotFound && linkGlyphRange.length > 0)
        // Use the first glyph of the link so wrapped links always probe an actual link glyph.
        let firstLinkGlyphRect = probeManager.boundingRect(
            forGlyphRange: NSRange(location: linkGlyphRange.location, length: 1),
            in: probeContainer
        )

        let view = HCNativeProseUIView(frame: CGRect(x: 0, y: 0, width: width, height: measuredHeight))
        view.text = combined
        let hit = view.link(at: CGPoint(x: firstLinkGlyphRect.midX, y: firstLinkGlyphRect.midY))
        #expect(hit == URL(string: "https://example.com/details"))
        // Tapping the very start ("公式前") must not hit the link.
        #expect(view.link(at: CGPoint(x: 4, y: 8)) == nil)
    }

    @Test func streamingInkAndNativeTableCellsUseUnifiedInlineCodeLayout() throws {
        let style = makeStyle(isDark: true)
        let width: CGFloat = 340

        // 1. Streaming ink view with inline code: verify cached layout syncs trailing ink fade alpha
        // on the initial fade frame and restores full opacity once settled (keeping prefix opaque).
        let prefixMarkdown = "前缀 `ReceiptMonthlyPDFExportSheet` 保持不透明，接着追加 "
        let fullMarkdown = prefixMarkdown + "`#475` 尾段"
        let initialText = HCNativeProseText.build([.paragraph(id: 0, text: prefixMarkdown)], style: style, cacheResult: false)
        let updatedText = HCNativeProseText.build([.paragraph(id: 0, text: fullMarkdown)], style: style, cacheResult: false)
        // Strip pill background color on a copy or probe the trailing `#475` glyph ink via clear pill color
        // so pixel alpha reflects the foreground glyph color directly.
        let transparentPillInitial = NSMutableAttributedString(attributedString: initialText)
        let transparentPillUpdated = NSMutableAttributedString(attributedString: updatedText)
        for mutable in [transparentPillInitial, transparentPillUpdated] {
            let full = NSRange(location: 0, length: mutable.length)
            mutable.enumerateAttribute(.hcInlineCode, in: full) { value, range, _ in
                if value is UIColor {
                    mutable.addAttribute(.hcInlineCode, value: UIColor.clear, range: range)
                }
            }
            mutable.addAttribute(.foregroundColor, value: UIColor.white, range: full)
        }
        let measuredHeight = HCNativeProseLayout.measure(transparentPillUpdated, width: width)
        let layoutProbe = HCNativeInlineCodeLayout(text: transparentPillUpdated, width: width)
        let prefixPill = try #require(layoutProbe.spanMetrics.first)
        let tailPill = try #require(layoutProbe.spanMetrics.last)
        #expect(prefixPill.pillRect != tailPill.pillRect)

        let streamingView = HCStreamingInkUIView(frame: CGRect(x: 0, y: 0, width: width, height: measuredHeight))
        streamingView.update(attributed: transparentPillInitial, reduceMotion: false)
        // Trigger incremental fade on the newly appended trailing span.
        streamingView.update(attributed: transparentPillUpdated, reduceMotion: false)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2.0
        format.opaque = false
        let fadingImg = try #require(UIGraphicsImageRenderer(size: streamingView.bounds.size, format: format).image { _ in
            streamingView.draw(streamingView.bounds)
        }.cgImage)

        // Settle the exact same view (reusing the cached HCNativeInlineCodeLayout) to full opacity
        // via the real window-attachment lifecycle (`reduceMotion = true` + `didMoveToWindow`).
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: max(200, measuredHeight)))
        streamingView.update(attributed: transparentPillUpdated, reduceMotion: true)
        window.addSubview(streamingView)
        defer { streamingView.removeFromSuperview() }
        let settledImg = try #require(UIGraphicsImageRenderer(size: streamingView.bounds.size, format: format).image { _ in
            streamingView.draw(streamingView.bounds)
        }.cgImage)

        let fadingPrefix = inkStats(in: fadingImg, rect: prefixPill.pillRect, scale: 2.0)
        let fadingTail = inkStats(in: fadingImg, rect: tailPill.pillRect, scale: 2.0)
        let settledPrefix = inkStats(in: settledImg, rect: prefixPill.pillRect, scale: 2.0)
        let settledTail = inkStats(in: settledImg, rect: tailPill.pillRect, scale: 2.0)

        #expect(fadingPrefix.maxAlpha >= 240, "Prefix text should remain fully opaque during tail fade")
        #expect(settledPrefix.maxAlpha >= 240)
        #expect(fadingTail.pixelCount > 10 && settledTail.pixelCount > 10)
        #expect(
            fadingTail.maxAlpha < settledTail.maxAlpha && fadingTail.meanAlpha < settledTail.meanAlpha - 20,
            "Fading tail alpha (max=\(fadingTail.maxAlpha), mean=\(fadingTail.meanAlpha)) must be lower than settled (max=\(settledTail.maxAlpha), mean=\(settledTail.meanAlpha))"
        )
        #expect(settledTail.maxAlpha >= 240, "Settled tail must restore full foreground opacity")

        // 2. Native table layout caches unified inline-code layouts per cell and keeps zero-lineSpacing
        // wrapped pills non-overlapping without clipping.
        let palette = HappyClawPalette(scheme: .orange, isDark: true, useAnthropicSerif: false)
        let tableLayout = HCNativeTableLayout(
            headers: ["模块", "说明"],
            rows: [
                ["`UtilityStructuredExtractor`", "修复多行中英混排 `PicksSyncDestinationPolicy` 与 `#475` 底块错位问题"],
            ],
            palette: palette,
            style: style,
            availableWidth: width
        )
        #expect(tableLayout.cellInlineCodeLayouts.count == 2)
        let cell0 = try #require(tableLayout.cellInlineCodeLayouts[1][0])
        let cell1 = try #require(tableLayout.cellInlineCodeLayouts[1][1])
        for cellLayout in [cell0, cell1] {
            for metric in cellLayout.spanMetrics {
                #expect(abs(metric.pillRect.midY - metric.glyphBounds.midY) <= 1.0)
                #expect(metric.pillRect.height <= metric.fontLineHeight + 4.0)
                #expect(metric.pillRect.maxY <= cellLayout.height)
            }
            // Even with zero lineSpacing in narrow table cells, consecutive wrapped pill lines must never overlap.
            let sortedByY = cellLayout.spanMetrics.sorted { $0.baselineY < $1.baselineY }
            for i in 1..<sortedByY.count where abs(sortedByY[i].baselineY - sortedByY[i - 1].baselineY) > 1.0 {
                #expect(
                    sortedByY[i].pillRect.minY >= sortedByY[i - 1].pillRect.maxY - 0.01,
                    "Zero-lineSpacing table pills overlapped: prevMaxY=\(sortedByY[i - 1].pillRect.maxY), nextMinY=\(sortedByY[i].pillRect.minY)"
                )
            }
        }
        let tableView = HCNativeTableUIView(frame: CGRect(origin: .zero, size: tableLayout.size))
        tableView.layout = tableLayout
        let tableImg = UIGraphicsImageRenderer(size: tableView.bounds.size).image { _ in
            tableView.draw(tableView.bounds)
        }
        #expect(tableImg.size == tableLayout.size)
    }

    @Test func naturalWidthMeasurementIgnoresCenterAndRightTableAlignments() throws {
        let style = makeStyle(isDark: false)
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)

        func alignedInlineCode(_ alignment: NSTextAlignment) -> NSAttributedString {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakStrategy = []
            paragraph.alignment = alignment
            return HCNativeProseText.inline("`#469`", font: style.body, color: style.primary, paragraph: paragraph, style: style, cacheResult: false)
        }

        let leftSize = HCNativeInlineCodeLayout.measureNaturalSize(of: alignedInlineCode(.left))
        let centerSize = HCNativeInlineCodeLayout.measureNaturalSize(of: alignedInlineCode(.center))
        let rightSize = HCNativeInlineCodeLayout.measureNaturalSize(of: alignedInlineCode(.right))
        #expect(leftSize.width > 0 && leftSize.width < 200)
        #expect(centerSize == leftSize)
        #expect(rightSize == leftSize)

        // Short inline-code columns with center/trailing GFM alignment must stay compact instead of
        // expanding to container width and squeezing the description column.
        let longDescription = String(repeating: "这是需要充足宽度的长说明列内容，不能被居中或右对齐的短代码列挤窄。", count: 3)
        let availableWidth: CGFloat = 520
        let table = HCNativeTableLayout(
            headers: ["左", "中", "右", "说明"],
            rows: [["`a`", "`b`", "`c`", longDescription]],
            alignments: [.leading, .center, .trailing, .leading],
            palette: palette,
            style: style,
            availableWidth: availableWidth
        )
        #expect(table.columnWidths.count == 4)
        #expect(table.columnWidths[0] == HCNativeTableLayout.minimumColumnWidth)
        #expect(table.columnWidths[1] == HCNativeTableLayout.minimumColumnWidth)
        #expect(table.columnWidths[2] == HCNativeTableLayout.minimumColumnWidth)
        #expect(table.columnWidths[3] == availableWidth - HCNativeTableLayout.minimumColumnWidth * 3)
        #expect(table.columnWidths[3] > table.columnWidths[1] * 2)

        // Also verify zero-lineSpacing wrapped heading inline-code pills do not vertically overlap.
        let headingText = HCNativeProseText.build(
            [.heading(id: 0, level: 2, text: "`ReceiptMonthlyPDFExportSheet` 与 `UtilityStructuredExtractor`")],
            style: style,
            cacheResult: false
        )
        let headingLayout = HCNativeInlineCodeLayout(text: headingText, width: 220)
        #expect(headingLayout.spanMetrics.count >= 2)
        let headingSorted = headingLayout.spanMetrics.sorted { $0.baselineY < $1.baselineY }
        for i in 1..<headingSorted.count where abs(headingSorted[i].baselineY - headingSorted[i - 1].baselineY) > 1.0 {
            #expect(headingSorted[i].pillRect.minY >= headingSorted[i - 1].pillRect.maxY - 0.01)
        }
    }

    @Test func adjacentBlocksPreserveParagraphStyleOnSeparatorNewline() {
        let style = makeStyle(isDark: false)
        let blocks: [MarkdownBlock] = [
            .bullet(id: 0, text: "第一项结尾是 `AlphaCode`"),
            .bullet(id: 1, text: "第二项包含 `BetaCode`"),
        ]
        let text = HCNativeProseText.build(blocks, style: style, cacheResult: false)
        let newlineIndex = (text.string as NSString).range(of: "\n").location
        #expect(newlineIndex != NSNotFound)

        let prevPara = text.attribute(.paragraphStyle, at: newlineIndex - 1, effectiveRange: nil) as? NSParagraphStyle
        let nlPara = text.attribute(.paragraphStyle, at: newlineIndex, effectiveRange: nil) as? NSParagraphStyle
        #expect(nlPara == prevPara)
        #expect(text.attribute(.hcInlineCode, at: newlineIndex, effectiveRange: nil) == nil)
        #expect(text.attribute(.hcLink, at: newlineIndex, effectiveRange: nil) == nil)
    }
}
#endif
