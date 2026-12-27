import CoreGraphics
import HappyClawChatUI
import Testing
import HappyClawCore
import HappyClawDesignSystem
@testable import HappyClawFeatures

/// The share sheet's render key and spoken text.
struct ShareCardSheetTextTests {
    typealias Sheet = HCMessageShareCardSheet

    private func palette(fontFamily: HCFontFamily = .system, codeFontSize: Double = 14, serif: Bool = false,
                         accent: HCBrandAccentPreset? = nil) -> HappyClawPalette {
        let base = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
        return HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: serif, fontFamily: fontFamily,
                                textSize: .standard, wrapsCodeLines: true, codeFontSize: codeFontSize,
                                brandAccentPreset: accent ?? base.brandAccentPreset,
                                assistantIconStyle: base.assistantIconStyle, reduceGlassEffects: true)
    }

    @Test func renderKeyChangesWithEverythingTheCardDraws() {
        func key(_ palette: HappyClawPalette, style: String = "wide", dark: Bool = false, metadata: Bool = true) -> String {
            Sheet.renderKey(style: style, dark: dark, showMetadata: metadata, palette: palette)
        }
        let base = key(palette())
        #expect(key(palette()) == base)
        #expect(key(palette(fontFamily: .rounded)) != base)
        #expect(key(palette(codeFontSize: 15)) != base)
        #expect(key(palette(serif: true)) != base)
        let otherAccent = HCBrandAccentPreset.allCases.first { $0 != palette().brandAccentPreset }
        if let otherAccent { #expect(key(palette(accent: otherAccent)) != base) }
        #expect(key(palette(), style: "phone") != base)
        #expect(key(palette(), dark: true) != base)
        #expect(key(palette(), metadata: false) != base)
    }

    @Test func previewLabelReadsTheStartOfTheReplyAndTheSize() {
        let content = "# 迁移方案\n\n本次重构把**消息存储**从 `UserDefaults` 迁到按账号隔离的 SQLite，兼顾离线可见与多窗口一致性。"
        let label = Sheet.previewLabel(content: content, pixelSize: CGSize(width: 1440, height: 3200))
        #expect(label.hasPrefix("分享图片预览：迁移方案 本次重构把消息存储从 UserDefaults"))
        #expect(!label.contains("**") && !label.contains("#") && !label.contains("`"))
        #expect(label.hasSuffix("…，1440 × 3200 像素"))
        // Before the image exists there is no size; a short reply is read whole.
        #expect(Sheet.previewLabel(content: "好的", pixelSize: nil) == "分享图片预览：好的")
        #expect(Sheet.previewLabel(content: "", pixelSize: nil) == "分享图片预览")
    }

    @Test func excerptIsBoundedForHugeReplies() {
        let huge = String(repeating: "很长的内容。", count: 100_000)
        let excerpt = Sheet.plainExcerpt(huge, length: Sheet.previewExcerptLength)
        #expect(excerpt.count == Sheet.previewExcerptLength + 1)
        #expect(excerpt.hasSuffix("…"))
    }

    @Test func announcementAndTooLongNotice() {
        let size = CGSize(width: 1440, height: 9000)
        #expect(Sheet.exportAnnouncement(pixelSize: size, clipped: false) == "分享图片已生成，1440 × 9000 像素")
        #expect(Sheet.exportAnnouncement(pixelSize: size, clipped: true).hasSuffix("只包含回复的前面部分"))
        let notice = Sheet.tooLongNotice(bytes: HCShareCardLayout.maxContentBytes + 1)
        #expect(notice.contains("导出 Markdown"))
    }
}
