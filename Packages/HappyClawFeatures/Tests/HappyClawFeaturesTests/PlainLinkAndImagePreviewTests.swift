import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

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

    @Test("Preserves inline code spans and existing Markdown links while linking plain URLs")
    func applyingPlainLinksRespectsCodeAndExistingLinks() throws {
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

        // Intentional Markdown link whose visible label starts with a different URL must keep its real destination
        let spoofRaw = "[https://trusted.example 说明](https://evil.example)"
        let spoofParsed = try #require(InlineMarkdown.attributed(spoofRaw, cacheResult: false))
        let spoofLinked = ChatPlainLinkDetector.applyingPlainLinks(to: spoofParsed)
        let spoofLinks = spoofLinked.runs.compactMap { $0.link?.absoluteString }
        #expect(spoofLinks == ["https://evil.example"])
    }

    @Test("Text without URL prefixes returns immediately with no matches")
    func fastPathForPlainChineseText() {
        #expect(ChatPlainLinkDetector.matches(in: "这段话里没有网址，只有 AppIcon.icon 和 config.json。").isEmpty)
    }

    @Test("Image preview requests produce distinct stable identifiers for attachments and markdown images")
    func imagePreviewRequestIdentifiers() {
        let attachment = MessageAttachment(type: "image", data: "AAAA", mimeType: "image/png", name: "a.png")
        let req1 = ChatImagePreviewRequest.attachment(chatJid: "web:1", messageId: "m1", attachmentIndex: 0, attachment: attachment)
        let req2 = ChatImagePreviewRequest.attachment(chatJid: "web:1", messageId: "m1", attachmentIndex: 1, attachment: attachment)
        let req3 = ChatImagePreviewRequest.attachment(chatJid: "web:2", messageId: "m1", attachmentIndex: 0, attachment: attachment)

        #expect(req1.id != req2.id)
        #expect(req1.id != req3.id)
    }
}
