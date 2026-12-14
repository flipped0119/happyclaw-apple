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
