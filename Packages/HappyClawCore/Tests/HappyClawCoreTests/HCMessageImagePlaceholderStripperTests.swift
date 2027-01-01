import Testing
@testable import HappyClawCore

@Suite("HCMessageImagePlaceholderStripper")
struct HCMessageImagePlaceholderStripperTests {
    @Test("Does not strip anything when hasImageAttachments is false")
    func preservesTextWithoutImageAttachments() {
        let samples = [
            "[图片]",
            "[图片: photo.jpg]",
            "[图片：/tmp/screenshot.png]",
            "[图片: a.png]\n请帮我看看",
            "[图片: a.png] 请帮我看看",
        ]
        for sample in samples {
            #expect(
                HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                    from: sample,
                    hasImageAttachments: false
                ) == sample
            )
        }
    }

    @Test("Strips pure single and multi-image placeholder messages to empty string")
    func stripsPureImagePlaceholderMessages() {
        let pureCases = [
            "[图片]",
            "  [图片]  ",
            "[图片: IMG_001.jpg]",
            "[图片：/workspace/group/output/chart.png]",
            "[图片: shot [v2].png]",
            "[图片: a.png]\n[图片: b.jpg]",
            "\n\n[图片]\n\n[图片: a.png]\n[图片：b.webp]\n\n",
            "[图片: a.png] [图片: b.png]",
            "[图片: a.png]\r\n[图片: b.png]\r\n",
        ]
        for sample in pureCases {
            #expect(
                HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                    from: sample,
                    hasImageAttachments: true
                ) == ""
            )
        }
    }

    @Test("Strips leading placeholders while keeping message body text intact")
    func stripsLeadingPlaceholdersKeepingBody() {
        #expect(
            HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                from: "[图片: photo.jpg]\n帮我看看这张图",
                hasImageAttachments: true
            ) == "帮我看看这张图"
        )
        #expect(
            HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                from: "\n[图片: a.png]\n[图片：b.png]\n\n请对比这两张截图\n第二行说明",
                hasImageAttachments: true
            ) == "请对比这两张截图\n第二行说明"
        )
        #expect(
            HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                from: "[图片] 帮我看看",
                hasImageAttachments: true
            ) == "帮我看看"
        )
        #expect(
            HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                from: "[图片: a.png] [图片: b.png]   说明 [v2]",
                hasImageAttachments: true
            ) == "说明 [v2]"
        )
    }

    @Test("Strips standalone placeholder lines after or between body lines")
    func stripsStandalonePlaceholderLines() {
        #expect(
            HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                from: "请看这张截图\n[图片: screen.png]",
                hasImageAttachments: true
            ) == "请看这张截图"
        )
        #expect(
            HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                from: "请看这张截图\n\n[图片: a.png]\n[图片: b.png]\n",
                hasImageAttachments: true
            ) == "请看这张截图"
        )
        #expect(
            HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                from: "第一段\n[图片: mid.png]\n第二段",
                hasImageAttachments: true
            ) == "第一段\n第二段"
        )
    }

    @Test("Never strips error or status placeholders even when hasImageAttachments is true")
    func preservesErrorAndStatusPlaceholders() {
        let protectedCases = [
            "[图片下载失败：网络超时]",
            "[图片下载失败]",
            "[图片过大，无法加载]",
            "[图片过大 (25 MB)]",
            "[图片（保存失败）]",
            "[图片(保存失败)]",
            "[图片消息（暂不支持预览）]",
            "[图片消息（已过期）]",
            "[图片: ]",
            "[图片：   ]",
            "[图片: unclosed.png",
        ]
        for sample in protectedCases {
            #expect(
                HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                    from: sample,
                    hasImageAttachments: true
                ) == sample
            )
        }
    }

    @Test("Strips valid placeholder while preserving adjacent error notice")
    func stripsValidPlaceholderNextToErrorNotice() {
        #expect(
            HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                from: "[图片: ok.png]\n[图片下载失败：404]",
                hasImageAttachments: true
            ) == "[图片下载失败：404]"
        )
        #expect(
            HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                from: "[图片（保存失败）]\n[图片: ok.png]",
                hasImageAttachments: true
            ) == "[图片（保存失败）]"
        )
    }

    @Test("Preserves mid-sentence mentions and fenced code blocks")
    func preservesMidSentenceAndCodeBlocks() {
        let midSentence = "请检查 [图片: a.png] 里的报错信息"
        #expect(
            HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                from: midSentence,
                hasImageAttachments: true
            ) == midSentence
        )

        let codeBlock = "示例：\n```\n[图片: sample.png]\n[图片]\n```"
        #expect(
            HCMessageImagePlaceholderStripper.stripLeadingImagePlaceholders(
                from: codeBlock,
                hasImageAttachments: true
            ) == codeBlock
        )
    }
}
