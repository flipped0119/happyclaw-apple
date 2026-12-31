import CoreGraphics
import HappyClawChatUI
import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures
import HappyClawFeatureSupport

@Suite("ChatPlainLinkDetector & ChatImagePreviewRequest")
struct PlainLinkAndImagePreviewTests {

    @Test("Detects explicit plain web and contact URLs while ignoring filenames and unsafe schemes")
    func detectsExplicitSafeLinksOnly() {
        let text = """
        打开 https://github.com/flipped0119/happyclaw-apple 和 www.apple.com/cn，
        联系 mailto:hi@example.com。
        忽略文件名 AppIcon.icon、main.swift、v0.4.1，
        忽略危险协议 javascript:alert(1)、file:///etc/passwd、customapp://launch。
        """

        let matches = ChatPlainLinkDetector.matches(in: text)
        let urls = matches.map(\.url.absoluteString)
        #expect(urls.contains("https://github.com/flipped0119/happyclaw-apple"))
        #expect(urls.contains { $0.contains("apple.com/cn") })
        #expect(urls.contains("mailto:hi@example.com"))
        #expect(!urls.contains { $0.contains("AppIcon") || $0.contains("main.swift") || $0.contains("javascript:") || $0.contains("file:") || $0.contains("customapp:") })
    }

    @Test("Preserves inline code spans, explicit Markdown links with same-prefix labels, and repairs CJK-swallowed autolinks")
    func applyingPlainLinksRespectsCodeExplicitLinksAndPunycodeAutolinks() throws {
        let raw = "访问 [官网](https://a.example) 或 https://b.example/path，但代码 `https://code.example` 不要变链接。"
        let parsed = try #require(InlineMarkdown.attributed(raw, cacheResult: false))
        let linked = ChatPlainLinkDetector.applyingPlainLinks(to: parsed)

        let links = linked.runs.compactMap { run -> (text: String, url: URL)? in
            guard let url = run.link else { return nil }
            return (String(linked[run.range].characters), url)
        }

        #expect(links.count == 2)
        #expect(links[0].text == "官网")
        #expect(links[0].url.absoluteString == "https://a.example")
        #expect(links[1].text == "https://b.example/path")
        #expect(links[1].url.absoluteString == "https://b.example/path")

        // Legitimate Unicode path/query URLs must stay intact, while trailing CJK punctuation is trimmed
        let wikiPure = ChatPlainLinkDetector.linkedInlineMarkdown("见 https://zh.wikipedia.org/wiki/苹果 词条", cacheResult: false)
        let wikiPureLinks = wikiPure.runs.compactMap { run -> (String, String)? in
            guard let url = run.link else { return nil }
            return (String(wikiPure[run.range].characters), url.absoluteString.removingPercentEncoding ?? url.absoluteString)
        }
        #expect(wikiPureLinks.count == 1)
        #expect(wikiPureLinks.first?.0 == "https://zh.wikipedia.org/wiki/苹果")
        #expect(wikiPureLinks.first?.1 == "https://zh.wikipedia.org/wiki/苹果")

        let queryPure = ChatPlainLinkDetector.linkedInlineMarkdown("搜 https://example.com/search?q=苹果 即可", cacheResult: false)
        let queryLinks = queryPure.runs.compactMap { run -> (String, String)? in
            guard let url = run.link else { return nil }
            return (String(queryPure[run.range].characters), url.absoluteString.removingPercentEncoding ?? url.absoluteString)
        }
        #expect(queryLinks.count == 1)
        #expect(queryLinks.first?.0 == "https://example.com/search?q=苹果")
        #expect(queryLinks.first?.1 == "https://example.com/search?q=苹果")

        let wikiComma = ChatPlainLinkDetector.linkedInlineMarkdown("见 https://zh.wikipedia.org/wiki/苹果，这里有说明", cacheResult: true)
        let wikiCommaLinks = wikiComma.runs.compactMap { run -> (String, String)? in
            guard let url = run.link else { return nil }
            return (String(wikiComma[run.range].characters), url.absoluteString.removingPercentEncoding ?? url.absoluteString)
        }
        #expect(wikiCommaLinks.count == 1)
        #expect(wikiCommaLinks.first?.0 == "https://zh.wikipedia.org/wiki/苹果")
        #expect(wikiCommaLinks.first?.1 == "https://zh.wikipedia.org/wiki/苹果")

        // Bare domain followed by CJK punctuation (which Foundation punycode-encodes as xn--...)
        for (input, expectedText, expectedHost) in [
            ("看 https://example.com，谢谢", "https://example.com", "example.com"),
            ("看 www.example.com，中文", "www.example.com", "www.example.com"),
        ] {
            let p = try #require(InlineMarkdown.attributed(input, cacheResult: false))
            let fixed = ChatPlainLinkDetector.applyingPlainLinks(to: p)
            let found = fixed.runs.compactMap { run -> (String, URL)? in
                guard let url = run.link else { return nil }
                return (String(fixed[run.range].characters), url)
            }
            #expect(found.count == 1)
            #expect(found.first?.0 == expectedText)
            #expect(found.first?.1.host == expectedHost)
        }

        // Explicit Markdown links whose visible label starts with a URL sharing the same prefix must NEVER be truncated
        for (markdown, expectedURL) in [
            ("[https://example.com 文档](https://example.com/docs)", "https://example.com/docs"),
            ("[https://example.com/v1(说明)](https://example.com/v1/changelog)", "https://example.com/v1/changelog"),
            ("[https://github.com官方](https://github.com.evil.example)", "https://github.com.evil.example"),
            ("[https://trusted.example 说明](https://evil.example)", "https://evil.example"),
        ] {
            let p = try #require(InlineMarkdown.attributed(markdown, cacheResult: false))
            let result = ChatPlainLinkDetector.applyingPlainLinks(to: p)
            let urls = result.runs.compactMap { $0.link?.absoluteString }
            #expect(urls == [expectedURL])
        }
    }

    @Test("Handles leading emoji surrogate pairs and combining marks without range drift")
    func unicodeScalarRangeAccuracy() {
        let emojiAttr = AttributedString("🚀🎉 https://example.com/ok 结束")
        let emojiLinked = ChatPlainLinkDetector.applyingPlainLinks(to: emojiAttr)
        let emojiFound = emojiLinked.runs.compactMap { run -> (String, String)? in
            guard let url = run.link else { return nil }
            return (String(emojiLinked[run.range].characters), url.absoluteString)
        }
        #expect(emojiFound.count == 1)
        #expect(emojiFound.first?.0 == "https://example.com/ok")
        #expect(emojiFound.first?.1 == "https://example.com/ok")

        // Decomposed combining mark before URL (1 Character = 2 UnicodeScalars) must not shift the link range
        let combiningAttr = AttributedString("cafe\u{0301} https://example.com/ok suffix")
        let combiningLinked = ChatPlainLinkDetector.applyingPlainLinks(to: combiningAttr)
        let combiningFound = combiningLinked.runs.compactMap { run -> (String, String)? in
            guard let url = run.link else { return nil }
            return (String(String.UnicodeScalarView(combiningLinked[run.range].unicodeScalars)), url.absoluteString)
        }
        #expect(combiningFound.count == 1)
        #expect(combiningFound.first?.0 == "https://example.com/ok")
        #expect(combiningFound.first?.1 == "https://example.com/ok")
    }

    @Test("Text without URL prefixes returns immediately with no matches")
    func fastPathForPlainChineseText() {
        #expect(ChatPlainLinkDetector.matches(in: "这段话里没有网址，只有 AppIcon.icon 和 config.json。").isEmpty)
    }

    @Test("Image preview requests produce distinct stable identifiers for attachments and markdown images")
    func imagePreviewRequestIdentifiers() throws {
        let attachment = MessageAttachment(type: "image", data: "AAAA", mimeType: "image/png", name: "a.png")
        let req1 = ChatImagePreviewRequest.attachment(chatJid: "web:1", messageId: "m1", attachmentIndex: 0, attachment: attachment)
        let req2 = ChatImagePreviewRequest.attachment(chatJid: "web:1", messageId: "m1", attachmentIndex: 1, attachment: attachment)
        let req3 = ChatImagePreviewRequest.attachment(chatJid: "web:2", messageId: "m1", attachmentIndex: 0, attachment: attachment)
        #expect(req1.id != req2.id)
        #expect(req1.id != req3.id)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let cgImage = try #require(ctx.makeImage())
        let bitmap = ChatBitmap(cgImage: cgImage)
        let md1 = ChatImagePreviewRequest.markdown(data: Data([1]), bitmap: bitmap, identity: "a.png", saveKey: "md:s1|a.png", alt: "A")
        let md2 = ChatImagePreviewRequest.markdown(data: Data([1]), bitmap: bitmap, identity: "a.png", saveKey: "md:s2|a.png", alt: "A")
        #expect(md1.id != md2.id)
        #expect(md1.id != req1.id)
    }

    @Test("Lossy attachment decoding preserves image attachments and server indices when mixed with non-image entries")
    func lossyMixedAttachmentsKeepIndices() throws {
        let json = """
        {
          "id": "m-mixed",
          "chat_jid": "web:w1#agent:s1",
          "sender": "user",
          "sender_name": "me",
          "content": "看图",
          "timestamp": "2026-12-15T00:00:00Z",
          "is_from_me": false,
          "attachments": [
            {"type": "automation_run_context", "automationId": "a1", "text": "ctx"},
            {"type": "image", "data": "iVBORw0KGgo=", "mimeType": "image/png", "hasOriginal": true}
          ]
        }
        """
        let msg = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        let atts = try #require(msg.attachments)
        #expect(atts.count == 2)
        #expect(atts[0].isImage == false)
        #expect(atts[1].isImage == true)
        #expect(atts[1].hasOriginal == true)
    }

    @Test("Multi-URL CJK runs and bare domain + CJK preserve every URL cleanly")
    func multiURLCJKRunsAndWebLinksFilter() {
        let multi = ChatPlainLinkDetector.linkedInlineMarkdown("参考https://a.example，以及https://b.example、https://c.example", cacheResult: false)
        let urls = multi.runs.compactMap { $0.link?.absoluteString }
        #expect(urls == ["https://a.example", "https://b.example", "https://c.example"])

        let domainCJK = ChatPlainLinkDetector.linkedInlineMarkdown("看 https://example.com中文，谢谢", cacheResult: false)
        let domainURLs = domainCJK.runs.compactMap { $0.link?.absoluteString }
        #expect(domainURLs == ["https://example.com"])

        let noCommaCJK = ChatPlainLinkDetector.linkedInlineMarkdown("看 https://example.com中文", cacheResult: false)
        let noCommaURLs = noCommaCJK.runs.compactMap { $0.link?.absoluteString }
        #expect(noCommaURLs == ["https://example.com"])

        // HCLinkPolicy.webLinks must not treat README.md / deploy.sh as web links
        let menuLinks = HCLinkPolicy.webLinks(in: "更新 README.md 和 deploy.sh，详情见 HTTPS://Example.COM/docs")
        #expect(menuLinks.map { $0.host?.lowercased() } == ["example.com"])
    }

    @Test("Syntax highlighter preserves JSON keys, ignores Rust lifetimes, and highlights block comments; Mermaid parses hyphenated IDs and -- label -->")
    func syntaxHighlighterAndMermaidFixes() throws {
        let jsonCode = #"{"host": "localhost", "port": 8080}"#
        let jsonSpans = HCSyntaxHighlighter.tokenize(jsonCode, language: "json")
        // Last span covering `"host"` must be `.type` (key), not overwritten by `.string`
        let hostRange = (jsonCode as NSString).range(of: "\"host\"")
        let lastHostSpan = jsonSpans.last { $0.range == hostRange }
        #expect(lastHostSpan?.kind == .type)

        let rustCode = "fn parse<'a>(input: &'a str) -> &'a str"
        let rustSpans = HCSyntaxHighlighter.tokenize(rustCode, language: "rust")
        #expect(!rustSpans.contains { $0.kind == .string })

        let swiftCode = "/* block comment */\nlet x = 1"
        let swiftSpans = HCSyntaxHighlighter.tokenize(swiftCode, language: "swift")
        #expect(swiftSpans.contains { $0.kind == .comment })

        let mermaid = "flowchart LR\n  api-gateway[API] -- yes --> auth-service[Auth]\n  A[Start]-->B[End]\n  B-->>C"
        let edges = HCMermaidParser.parseEdges(mermaid)
        #expect(edges.count == 3)
        #expect(edges[0].from == "API")
        #expect(edges[0].label == "yes")
        #expect(edges[0].to == "Auth")
        #expect(edges[1].from == "Start")
        #expect(edges[1].to == "End")
        #expect(edges[2].from == "End")
        #expect(edges[2].to == "C")

        // Pathological unclosed quotes inside Mermaid bracket must never cause catastrophic ReDoS backtracking
        let redosInput = "flowchart LR\n  A[" + String(repeating: "\"", count: 60) + "-->B"
        #expect(HCMermaidParser.parseEdges(redosInput).isEmpty)

        // Explicit Markdown link targeting a real IDN (xn--) host must not be rewritten
        let idnRaw = "[https://example.com，详情](https://xn--bcher-kva.example)"
        let idnLinked = ChatPlainLinkDetector.linkedInlineMarkdown(idnRaw, cacheResult: false)
        #expect(idnLinked.runs.compactMap { $0.link?.absoluteString } == ["https://xn--bcher-kva.example"])

        // Normalized dot-only container path resolves to nil
        #expect(MarkdownImageSource.resolve("/workspace/group/.") == nil)

        // Thumbnail fittedSize preserves aspect ratio without upscaling medium images or inflating banner height
        #expect(AttachmentBitmapView.fittedSize(pixelWidth: 1200, pixelHeight: 100, maxWidth: 240, maxHeight: 260) == CGSize(width: 240, height: 20))
        #expect(AttachmentBitmapView.fittedSize(pixelWidth: 150, pixelHeight: 150, maxWidth: 240, maxHeight: 260) == CGSize(width: 150, height: 150))
        #expect(AttachmentBitmapView.fittedSize(pixelWidth: 240, pixelHeight: 420, maxWidth: 240, maxHeight: 260) == CGSize(width: 149, height: 260))

        // MarkdownImageView aspect-aware compact display sizing & caption filtering
        #expect(MarkdownImageView.fittedDisplaySize(pixelWidth: 1024, pixelHeight: 1024, style: .standard) == CGSize(width: 200, height: 200))
        #expect(MarkdownImageView.fittedDisplaySize(pixelWidth: 1600, pixelHeight: 900, style: .standard) == CGSize(width: 260, height: 146))
        #expect(MarkdownImageView.fittedDisplaySize(pixelWidth: 1024, pixelHeight: 1024, style: .tableCell) == CGSize(width: 96, height: 96))
        #expect(MarkdownImageView.fittedDisplaySize(pixelWidth: 640, pixelHeight: 480, style: .gridTile) == CGSize(width: 136, height: 136))
        #expect(MarkdownImageView.fittedDisplaySize(pixelWidth: 60, pixelHeight: 40, style: .standard) == CGSize(width: 90, height: 60))
        #expect(MarkdownImageView.fittedDisplaySize(pixelWidth: 1200, pixelHeight: 100, style: .standard) == CGSize(width: 260, height: 22))
        #expect(MarkdownImageView.fittedDisplaySize(pixelWidth: 0, pixelHeight: .nan, style: .standard) == CGSize(width: 160, height: 110))
        #expect(MarkdownImageView.cleanCaption("HappyClaw Logo") == "HappyClaw Logo")
        #expect(MarkdownImageView.cleanCaption("图片") == nil)
        #expect(MarkdownImageView.cleanCaption("IMG") == nil)
        #expect(MarkdownImageView.cleanCaption("image") == nil)
        #expect(MarkdownImageView.cleanCaption("  ") == nil)
        #expect(MarkdownImageView.cleanCaption(String(repeating: "a", count: 81)) == nil)

        // Consecutive Markdown images group into a gallery segment while single images stay individual
        let galleryBlocks: [MarkdownBlock] = [
            .paragraph(id: 0, text: "对比："),
            .image(id: 1, alt: "A", source: .workspace("a.png")),
            .image(id: 2, alt: "B", source: .workspace("b.png")),
            .paragraph(id: 3, text: "单图："),
            .image(id: 4, alt: "C", source: .workspace("c.png")),
        ]
        let segs = HCNativeProse.segments(galleryBlocks)
        #expect(segs.count == 4)
        #expect(segs[1] == .images([galleryBlocks[1], galleryBlocks[2]]))
        #expect(segs[3] == .block(galleryBlocks[4]))

        // SwiftUI path gallery grouping (respects exportMode = false / true)
        let swGrouped = MarkdownProseText.groupConsecutiveImages(galleryBlocks, enabled: true)
        #expect(swGrouped == [
            .single(galleryBlocks[0]),
            .gallery([galleryBlocks[1], galleryBlocks[2]]),
            .single(galleryBlocks[3]),
            .single(galleryBlocks[4]),
        ])
        let swExport = MarkdownProseText.groupConsecutiveImages(galleryBlocks, enabled: false)
        #expect(swExport.count == 5)
        #expect(swExport[1] == .single(galleryBlocks[1]))

        // IDN domains stay intact while IPv4 / punycode TLDs followed by CJK trim cleanly
        let idnBare = ChatPlainLinkDetector.linkedInlineMarkdown("访问 https://sub.中文.com 查看", cacheResult: false)
        #expect(idnBare.runs.compactMap { $0.link?.host }.first?.contains("xn--") == true)
        #expect(ChatPlainLinkDetector.cleanBareDomainPrefix("https://sub.中文.com") == nil)
        #expect(ChatPlainLinkDetector.cleanBareDomainPrefix("http://198.51.100.10:8080中文")?.url.absoluteString == "http://198.51.100.10:8080")
        #expect(ChatPlainLinkDetector.cleanBareDomainPrefix("https://example.xn--fiqs8s中文")?.url.absoluteString == "https://example.xn--fiqs8s")

        // Inline Markdown images (including inside blockquotes) are excluded from the "文件" menu,
        // while non-image paths written with image syntax remain previewable as files.
        let mixedFileMsg = """
        ![1](shots/1.png) ![2](shots/2.png) ![3](shots/3.png)
        ![4](shots/4.png) ![5](shots/5.png) ![6](shots/6.png)
        > ![quote](shots/quote.png)
        ![报告](docs/report.pdf)
        修改了 `src/index.ts` 和 `docs/guide.md`。
        """
        let menuFiles = ChatMessageRow.menuFileReferences(in: mixedFileMsg)
        #expect(menuFiles == ["docs/report.pdf", "src/index.ts", "docs/guide.md"])

        // HCLinkPolicy.shortTitle keeps trailing path segments so sibling URLs stay distinguishable
        let runURL = try #require(URL(string: "https://github.com/flipped0119/happyclaw-apple/actions/runs/49402819512"))
        let prURL = try #require(URL(string: "https://github.com/flipped0119/happyclaw-apple/pull/285"))
        let wwwURL = try #require(URL(string: "https://www.mywww.example.com/path"))
        let twoSegSlash = try #require(URL(string: "https://example.com/foo/bar012345678901234567/"))
        let singleLongSeg = try #require(URL(string: "https://example.com/verylongsinglesegment0123456789abcdef"))
        let longHostOnly = try #require(URL(string: "https://very-long-subdomain-name-0123456789.example.com/"))
        let queryOnly = try #require(URL(string: "https://example.com/?token=12345"))
        let ipv4URL = try #require(URL(string: "http://198.51.100.10:8080/a/b/c/status-report-2026"))
        #expect(HCLinkPolicy.shortTitle(runURL) == "github.com/…/runs/49402819512")
        #expect(HCLinkPolicy.shortTitle(prURL) == "github.com/…/pull/285")
        #expect(HCLinkPolicy.shortTitle(runURL) != HCLinkPolicy.shortTitle(prURL))
        #expect(HCLinkPolicy.shortTitle(wwwURL) == "mywww.example.com/path")
        #expect(HCLinkPolicy.shortTitle(twoSegSlash) == "example.com/…/bar012345678901234567")
        #expect(HCLinkPolicy.shortTitle(twoSegSlash).count < "example.com/foo/bar012345678901234567".count)
        #expect(HCLinkPolicy.shortTitle(singleLongSeg).contains("…"))
        #expect(HCLinkPolicy.shortTitle(singleLongSeg).hasSuffix("456789abcdef"))
        #expect(HCLinkPolicy.shortTitle(longHostOnly).count <= 36)
        #expect(HCLinkPolicy.shortTitle(queryOnly) == "example.com")
        #expect(HCLinkPolicy.shortTitle(ipv4URL) == "198.51.100.10/…/c/status-report-2026")

        #expect(WorkspaceFileKind.classify("photo.heif") == .image)
        #expect(WorkspaceFileKind.classify("scan.tiff") == .image)
        #expect(WorkspaceFileKind.classify("hero.avif") == .image)
    }

    @Test("MarkdownImageStore.strippingCustomCwdPrefix handles whitespace and ignores relative customCwd")
    func strippingCustomCwdPrefixEdgeCases() {
        #expect(
            MarkdownImageStore.strippingCustomCwdPrefix(.workspace("srv/demo-app/out/a.png"), customCwd: "  /srv/demo-app/  ")
            == .workspace("out/a.png")
        )
        #expect(
            MarkdownImageStore.strippingCustomCwdPrefix(.workspace("relative/path/a.png"), customCwd: "relative/path")
            == .workspace("relative/path/a.png")
        )
    }

    @MainActor
    @Test("ChatImagePreviewHandler resolves conversation gallery snapshot and clears on dismiss")
    func imagePreviewHandlerGallerySnapshotLifecycle() {
        let att1 = MessageAttachment(type: "image", data: "QQ==", mimeType: "image/png", name: "1.png")
        let att2 = MessageAttachment(type: "image", data: "Qg==", mimeType: "image/png", name: "2.png")
        let messages = [
            ChatMessage(id: "m1", chatJid: "web:1", sender: "u", senderName: "Me", content: "", timestamp: "1", isFromMe: false, attachments: [att1, att2]),
        ]
        let req2 = ChatImagePreviewRequest.attachment(chatJid: "web:1", messageId: "m1", attachmentIndex: 1, attachment: att2)

        let handler = ChatImagePreviewHandler()
        handler.resolveGallery = { request in
            HCImageGalleryPolicy.collection(for: request, in: messages)
        }
        handler.present(req2)
        #expect(handler.presentedRequest?.id == req2.id)
        #expect(handler.presentedGallery?.count == 2)
        #expect(handler.presentedGallery?.initialIndex == 1)
        #expect(handler.presentedGallery?.pageIndicatorText(at: 1) == "2 / 2")

        handler.dismiss()
        #expect(handler.presentedRequest == nil)
        #expect(handler.presentedGallery == nil)

        // Without a resolver, falls back cleanly to a single-item collection.
        let standalone = ChatImagePreviewHandler()
        standalone.present(req2)
        #expect(standalone.presentedGallery?.count == 1)
        #expect(standalone.presentedGallery?.initialIndex == 0)
        standalone.presentedRequest = nil
        #expect(standalone.presentedGallery == nil)
    }
}
