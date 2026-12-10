import Foundation
import Testing
@testable import HappyClawCore

struct MarkdownImageTests {
    @Test func standaloneImageLineBecomesImageBlock() {
        let blocks = MarkdownReader.parse("前文\n![图表](outputs/chart.png)\n后文", cacheResult: false)
        #expect(blocks == [
            .paragraph(id: 0, text: "前文"),
            .image(id: 1, alt: "图表", source: .workspace("outputs/chart.png")),
            .paragraph(id: 2, text: "后文"),
        ])
    }

    @Test func remoteAndTitledImages() {
        let ref = MarkdownReader.imageReference(#"![logo](https://example.com/a.png "Logo")"#)
        #expect(ref?.alt == "logo")
        #expect(ref?.source == .remote(URL(string: "https://example.com/a.png")!))
        #expect(MarkdownReader.imageReference("![](<docs/my image.png>)")?.source == .workspace("docs/my image.png"))
        #expect(MarkdownReader.imageReference("![w](https://example.org/File_(1).png)")?.source
                == .remote(URL(string: "https://example.org/File_(1).png")!), "balanced parentheses stay in the URL")
    }

    @Test func workspacePathsAreNormalized() {
        #expect(MarkdownImageSource.resolve("./a/./b.png") == .workspace("a/b.png"))
        #expect(MarkdownImageSource.resolve("/outputs/x.jpg") == .workspace("outputs/x.jpg"))
        #expect(MarkdownImageSource.resolve("img%20one.png?v=2") == .workspace("img one.png"))
    }

    @Test func unsafeOrUnsupportedSourcesAreRejected() {
        #expect(MarkdownImageSource.resolve("../secret.png") == nil)
        #expect(MarkdownImageSource.resolve("a/../../b.png") == nil)
        #expect(MarkdownImageSource.resolve("data:image/png;base64,AAAA") == nil)
        #expect(MarkdownImageSource.resolve("file:///etc/passwd") == nil)
        #expect(MarkdownImageSource.resolve("") == nil)
        #expect(MarkdownImageSource.resolve("a\\..\\b.png") == nil)
        #expect(MarkdownImageSource.resolve("a%00.png") == nil)
    }

    @Test func inlineImagesStayInParagraph() {
        let blocks = MarkdownReader.parse("看这张 ![x](a.png) 图", cacheResult: false)
        #expect(blocks == [.paragraph(id: 0, text: "看这张 ![x](a.png) 图")])
        #expect(MarkdownReader.imageReference("[not image](a.png)") == nil)
    }
}

struct MarkdownImageSourceEdgeTests {
    @Test func leadingSchemeIsRejectedButColonInNameIsKept() {
        // A leading scheme is refused before and after decoding; a colon inside a name is fine.
        #expect(MarkdownImageSource.resolve("12:00.png") == .workspace("12:00.png"))
        #expect(MarkdownImageSource.resolve("shots/12:00.png") == .workspace("shots/12:00.png"))
        #expect(MarkdownImageSource.resolve("data:image/png;base64,AAAA") == nil)
        #expect(MarkdownImageSource.resolve("%6Aavascript:x") == nil)
        #expect(MarkdownImageSource.resolve("a%3Ab.png") == nil)
        #expect(MarkdownImageSource.resolve("a%3F.png?v=2") == .workspace("a?.png"), "encoded ? stays in the name")
    }

    @Test func encodedParentTraversalIsRejected() {
        #expect(MarkdownImageSource.resolve("%2e%2e/secret.png") == nil)
        #expect(MarkdownImageSource.resolve("outputs/%2E%2E/%2E%2E/etc.png") == nil)
        #expect(MarkdownImageSource.resolve("%252e%252e/secret.png") == nil)
        #expect(MarkdownImageSource.resolve("100%.png") == .workspace("100%.png"))
    }

    @Test func nonASCIIRemoteURLResolves() {
        guard case .remote(let url) = MarkdownImageSource.resolve("https://example.com/图 片.png") else {
            Issue.record("expected remote"); return
        }
        #expect(url.host == "example.com")
    }

    @Test func plainHTTPResolvesSoTheViewCanExplainTheRefusal() {
        #expect(MarkdownImageSource.resolve("http://example.com/a.png") == .remote(URL(string: "http://example.com/a.png")!))
    }
}
