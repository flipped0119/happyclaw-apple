import Testing
@testable import HappyClawKit

@Suite("StreamReveal")
struct StreamRevealTests {
    @Test("Reveals arrived text gradually, whole words only, and finish shows everything")
    func revealsEvenly() {
        var reveal = StreamReveal()
        reveal.receive("Hello there, this is a streamed reply that keeps going ", at: 0)
        #expect(!reveal.caughtUp)
        reveal.advance(to: 0.1)
        let first = String(reveal.shown)
        #expect(first.count < reveal.text.count)
        #expect(StreamWords.isBoundary(reveal.text, at: reveal.shown.endIndex))
        for i in 2...40 { reveal.advance(to: Double(i) * 0.1) }
        #expect(reveal.caughtUp)
        reveal.receive(reveal.text + "more", at: 4.1)
        reveal.finish()
        #expect(reveal.shown == reveal.text[...])
    }

    @Test("A replaced stream shows at once; Chinese reveals per character")
    func replacementAndCJK() {
        var reveal = StreamReveal()
        reveal.receive("第一段内容正在输出", at: 0)
        reveal.advance(to: 0.1)
        #expect(!reveal.shown.isEmpty)
        reveal.receive("完全不同的文本", at: 0.2)
        #expect(reveal.caughtUp)
        #expect(StreamWords.isBoundary("你好世界", at: "你好世界".index(after: "你好世界".startIndex)))
    }
}
