import Foundation
import Testing
@testable import HappyClawFeatures

@Suite("Chat link policy")
struct LinkPolicyTests {
    @Test func onlySafeSchemesOpen() {
        #expect(HCLinkPolicy.action(for: URL(string: "https://example.com/a")!) == .inApp(URL(string: "https://example.com/a")!))
        #expect(HCLinkPolicy.action(for: URL(string: "mailto:a@b.c")!) == .system(URL(string: "mailto:a@b.c")!))
        #expect(HCLinkPolicy.action(for: URL(string: "javascript:alert(1)")!) == .refuse)
        #expect(HCLinkPolicy.action(for: URL(string: "file:///etc/passwd")!) == .refuse)
        #expect(HCLinkPolicy.action(for: URL(string: "otherapp://do")!) == .refuse)
    }

    @Test func findsWebLinksOnceInOrder() {
        let text = "看 https://a.com/x 和 https://b.com，再看 https://a.com/x 与 mailto:c@d.e"
        #expect(HCLinkPolicy.webLinks(in: text).map(\.host) == ["a.com", "b.com"])
        #expect(HCLinkPolicy.webLinks(in: "没有链接").isEmpty)
    }
}

@Suite("Link press")
struct LinkPressTests {
    @Test func flagsWordsThatNameAnotherSite() {
        let url = URL(string: "https://evil.example/login")!
        #expect(HCLinkLookalike.mismatch(words: "github.com", url: url)?.opens == "evil.example")
        #expect(HCLinkLookalike.mismatch(words: "github.com", url: URL(string: "https://www.github.com/x")!) == nil)
        #expect(HCLinkLookalike.mismatch(words: "点这里", url: url) == nil)
    }

    @Test func findsLinkRanges() throws {
        let text = try AttributedString(markdown: "看 [文档](https://a.com/doc) 吧")
        let links = try #require(HCTextLinks(text))
        #expect(links.link(at: 2)?.url.host == "a.com")
        #expect(links.link(at: 0) == nil)
    }
}
