import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
@testable import HappyClawFeatures

/// The share card drawn for real through `ImageRenderer` and the band encoder.
///
/// Set `HC_SHARE_CARD_DUMP_DIR` (on the simulator: `TEST_RUNNER_HC_SHARE_CARD_DUMP_DIR`) to
/// write the sample cards there for a visual check.
@MainActor
struct ShareCardRenderTests {
    static let sample = """
    # 迁移方案：消息存储重构

    本次重构把**消息存储**从 `UserDefaults` 迁到按账号隔离的 SQLite，*兼顾* 离线可见与多窗口一致性。详见 [RFC-0001](https://example.com/rfc)，以及 ~~旧方案~~ 的问题。

    ## 一、要点

    1. 单写者 `EventRouter` 持有写门面
    2. 读路径统一走 `AsyncValueObservation`
       - 主线程 0 次 SQLite 写
       - 后台串行写队列
         - 流式 ≤50ms 合批
    3. 登出时整体销毁

    - [x] 建表与迁移
    - [ ] 补齐回放测试

    > 注意：阶段 1 只补拉**可见会话**的最新页，不可见会话在打开时由 REST 补齐。

    ## 二、性能对比

    | 指标 | 旧实现 (UserDefaults) | 新实现 (SQLite + GRDB) | 变化 |
    | --- | --- | --- | --- |
    | 冷启动加载 1 万条消息 | 820 ms | 95 ms | -88% |
    | 主线程写次数 / 分钟 | 340 | 0 | -100% |
    | 内存峰值 | 210 MB | 96 MB | -54% |
    | 切换会话首帧 | 140 ms | 18 ms | 快 7.8 倍 |

    ### 关键代码

    ```swift
    func commit(_ batch: [Event]) async throws {
        // Single writer: every persistent write goes through here.
        try await writer.write { db in
            for event in batch where event.isPersistent {
                try event.record.insert(db, onConflict: .replace)
            }
        }
        let count = batch.count, limit = 50 // 合批上限
        logger.info("committed \\(count) events, limit \\(limit)")
    }
    ```

    ```diff
    - let store = UserDefaults.standard
    + let store = try LocalStore.open(account: id)
    ```

    $$
    E = mc^2 + \\sum_{i=1}^{n} \\alpha_i \\cdot x_i
    $$

    ---

    ![架构图](arch.png)

    ![外部图](https://example.com/remote.png)

    结论：新存储在所有指标上都明显更好，建议本周合入。Mixed English and 中文 text should wrap nicely at the card width without awkward breaks.
    """

    private func theme(dark: Bool = false) -> HCShareCardTheme {
        HCShareCardTheme(appPalette: HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false), dark: dark)
    }

    private let header = HCShareCardHeader(title: "HappyClaw", subtitle: "个人工作区 · 存储重构",
                                           timestamp: "2026-12-13 10:24", model: "claude-opus-5-5")

    /// A 400 x 240 two-colour bitmap standing in for a loaded image.
    private func sampleBitmap() throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 400, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.25, green: 0.45, blue: 0.85, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 240))
        context.setFillColor(CGColor(srgbRed: 0.95, green: 0.65, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 40, y: 40, width: 160, height: 160))
        return try #require(context.makeImage())
    }

    private func images(for content: String) throws -> [Int: HCShareCardImage] {
        var result: [Int: HCShareCardImage] = [:]
        for case .image(let id, _, let source) in MarkdownReader.parse(content) {
            if case .remote = source {
                result[id] = .unavailable(HCShareCardImageLoader.blockedReason(.askConsent(host: "example.com")) ?? "")
            } else {
                result[id] = .bitmap(try sampleBitmap())
            }
        }
        return result
    }

    private func decode(_ png: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// RGB of the pixel at (x, y), y from the top.
    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        var rgba = [UInt8](repeating: 0, count: 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        rgba.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        }
        return Array(rgba.prefix(3))
    }

    private func dump(_ png: Data, _ name: String) {
        guard let directory = ProcessInfo.processInfo.environment["HC_SHARE_CARD_DUMP_DIR"], !directory.isEmpty else { return }
        try? png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    /// Corners are backdrop; the header bar (top) and footer bar (bottom) sit exactly one margin
    /// in, which proves the bands were stacked top to bottom and line up with what was drawn.
    private func expectFramed(_ image: CGImage, document: HCShareCardDocument, scale: CGFloat) throws {
        let backdrop = document.theme.tokens.groupedBackground
        let bar = document.theme.isDark ? document.theme.tokens.surface : document.theme.tokens.canvas
        func close(_ pixel: [UInt8], _ token: RGBColorToken) -> Bool {
            zip(pixel, [token.red, token.green, token.blue]).allSatisfy { abs(Double($0) / 255 - $1) < 0.02 }
        }
        let margin = Int(HCShareCardLayout.outerMargin(document.style) * scale)
        #expect(close(try pixel(image, x: image.width / 2, y: margin - 3), backdrop))
        #expect(close(try pixel(image, x: image.width / 2, y: margin + 6), bar))
        #expect(close(try pixel(image, x: image.width / 2, y: image.height - margin - 6), bar))
        #expect(close(try pixel(image, x: image.width / 2, y: image.height - margin + 3), backdrop))
        #expect(close(try pixel(image, x: 2, y: 2), backdrop))
    }

    // MARK: Layout

    @Test func tablesWidenTheWideCardAndWrapOnThePhone() {
        let wide = HCShareCardDocument.make(content: Self.sample, header: header, theme: theme(), style: .wide, images: [:])
        #expect(wide.cardWidth > HCShareCardLayout.defaultWidth)
        #expect(wide.cardWidth <= HCShareCardLayout.maxWidth)
        let phone = HCShareCardDocument.make(content: Self.sample, header: header, theme: theme(), style: .phone, images: [:])
        #expect(phone.cardWidth == HCShareCardLayout.phoneWidth)
        for columns in phone.tableColumns.values {
            #expect(columns.reduce(0, +) <= phone.contentWidth)
        }
        #expect(!wide.bodyClipped && !phone.bodyClipped)
    }

    @Test func plainReplyKeepsTheDefaultWidth() {
        let document = HCShareCardDocument.make(content: "你好，这是一段普通回复。", header: header, theme: theme(),
                                                style: .wide, images: [:])
        #expect(document.cardWidth == HCShareCardLayout.defaultWidth)
        #expect(document.tableColumns.isEmpty)
    }

    @Test func overlongBodyIsMarkedClipped() {
        let long = (0..<60).map { "第 \($0) 段：" + String(repeating: "很长的内容。", count: 20) }.joined(separator: "\n\n")
        let document = HCShareCardDocument.make(content: long, header: header, theme: theme(), style: .wide,
                                                images: [:], maxBodyHeight: 600)
        #expect(document.bodyClipped)
    }

    @Test func spacingKeepsListItemsTogether() {
        let item = MarkdownBlock.bullet(id: 1, text: "a"), next = MarkdownBlock.bullet(id: 2, text: "b")
        let paragraph = MarkdownBlock.paragraph(id: 3, text: "p")
        #expect(HCShareCardMarkdown.spacing(before: next, after: item) < HCShareCardMarkdown.spacing(before: paragraph, after: item))
        #expect(HCShareCardMarkdown.spacing(before: .heading(id: 4, level: 1, text: "H"), after: paragraph) > 16)
    }

    @Test func bulletMarkersCycleByDepth() {
        #expect([0, 1, 2, 3, -1].map(HCShareCardMarkdown.bulletShape(depth:)) == [.disc, .ring, .square, .disc, .disc])
    }

    @Test func inlineStylingDrawsLinksAndCodeForAStillImage() {
        let text = theme().inline("见 [文档](https://example.com) 与 `code`")
        #expect(!text.runs.contains { $0.link != nil })
        #expect(text.runs.contains { $0.underlineStyle != nil && String(text[$0.range].characters) == "文档" })
        #expect(text.runs.contains { $0.backgroundColor != nil && String(text[$0.range].characters) == "code" })
    }

    @Test func imageGateReasons() {
        #expect(HCShareCardImageLoader.blockedReason(.proceed) == nil)
        #expect(HCShareCardImageLoader.blockedReason(.askConsent(host: "a.com"))?.contains("a.com") == true)
        #expect(HCShareCardImageLoader.blockedReason(.unsupported("不是图片文件")) == "不是图片文件")
        #expect(HCShareCardImageLoader.slotKey(.workspace("img/a.png"), sessionKey: "web:w#agent:1") == "web:w#agent:1|workspace:img/a.png")
        #expect(HCShareCardImageLoader.slotKey(.remote(URL(string: "https://x.io/a.png")!), sessionKey: nil) == "|https://x.io/a.png")
    }

    // MARK: Export

    @Test func exportIsWholeAndUprightAcrossBands() async throws {
        let content = Self.sample
        let document = HCShareCardDocument.make(content: content, header: header, theme: theme(), style: .wide,
                                                images: try images(for: content))
        // A small band budget forces many bands, so seams and their order are exercised.
        let result = try await HCShareCardExporter.export(document, bandBudget: 400_000)
        #expect(result.plan.bands.count > 3)
        let image = try decode(result.png)
        #expect(image.width == result.plan.pixelWidth && image.height == result.plan.pixelHeight)
        #expect(CGFloat(image.width) == document.cardWidth * result.plan.scale)
        try expectFramed(image, document: document, scale: result.plan.scale)
        dump(result.png, "card-wide-light")
    }

    /// Every style in both appearances. `HC_SHARE_CARD_SAMPLE` names a Markdown file to draw
    /// instead of the built-in sample.
    @Test func dumpSampleVariants() async throws {
        let environment = ProcessInfo.processInfo.environment
        let content = environment["HC_SHARE_CARD_SAMPLE"].flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? Self.sample
        for (name, style, dark) in [("card-wide-dark", HCShareCardLayout.Style.wide, true),
                                    ("card-phone-light", .phone, false),
                                    ("card-phone-dark", .phone, true),
                                    ("card-sample-wide-light", .wide, false)] {
            let document = HCShareCardDocument.make(content: content, header: header, theme: theme(dark: dark), style: style,
                                                    images: try images(for: content))
            let result = try await HCShareCardExporter.export(document)
            let image = try decode(result.png)
            #expect(image.width == result.plan.pixelWidth)
            try expectFramed(image, document: document, scale: result.plan.scale)
            dump(result.png, name)
        }
    }

    @Test func longReplyExportsWholeWithoutAFade() async throws {
        let long = (0..<40).map { "## 第 \($0) 节\n\n" + String(repeating: "长回复内容，测试分段导出。", count: 12) }
            .joined(separator: "\n\n")
        let document = HCShareCardDocument.make(content: long, header: header, theme: theme(), style: .wide, images: [:])
        #expect(!document.bodyClipped)
        // A small pixel budget keeps the test quick and exercises the scale falling to its 1x floor.
        let result = try await HCShareCardExporter.export(document, maxPixels: 3_000_000, bandBudget: 1_000_000)
        #expect(result.size.height > 6_000)
        #expect(result.plan.scale == 1)
        #expect(result.plan.bands.count >= 4)
        let image = try decode(result.png)
        #expect(image.height == result.plan.pixelHeight)
        // Drawn whole, at 1x too: the footer bar sits exactly at the bottom.
        try expectFramed(image, document: document, scale: result.plan.scale)
    }

    @Test func cancelledExportStops() async throws {
        let document = HCShareCardDocument.make(content: Self.sample, header: header, theme: theme(), style: .wide, images: [:])
        let task = Task { @MainActor in try await HCShareCardExporter.export(document, bandBudget: 100_000) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
