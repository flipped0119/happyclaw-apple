import Testing
@testable import HappyClawFeatures

private struct Row: Identifiable, Equatable { let id: String }
private func rows(_ n: Int) -> [Row] { (0..<n).map { Row(id: "m\($0)") } }

@Suite("ChatRenderWindow")
struct ChatRenderWindowTests {
    @Test func opensWithTailPage() {
        let w = ChatRenderWindow()
        let all = rows(360)
        #expect(w.visible(all, sessionKey: "s").count == ChatRenderWindow.pageSize)
        #expect(w.visible(all, sessionKey: "s").last?.id == "m359")
        #expect(w.hiddenCount(all, sessionKey: "s") == 320)
        #expect(w.visible(rows(10), sessionKey: "s").count == 10)
    }

    @Test func revealOlderGrowsByPageAndStopsAtTop() {
        var w = ChatRenderWindow()
        let all = rows(90)
        let first = w.revealOlder(all, sessionKey: "s")
        #expect(first)
        #expect(w.visible(all, sessionKey: "s").first?.id == "m10")
        let second = w.revealOlder(all, sessionKey: "s")
        #expect(second)
        #expect(w.hiddenCount(all, sessionKey: "s") == 0)
        let third = w.revealOlder(all, sessionKey: "s")
        #expect(!third)
    }

    @Test func newMessagesDoNotPushRowsOut() {
        var w = ChatRenderWindow()
        var all = rows(100)
        w.revealOlder(all, sessionKey: "s")
        let first = w.visible(all, sessionKey: "s").first?.id
        all.append(contentsOf: (100..<110).map { Row(id: "m\($0)") })
        #expect(w.visible(all, sessionKey: "s").first?.id == first)
    }

    @Test func sessionChangeResetsToTail() {
        var w = ChatRenderWindow()
        let all = rows(200)
        w.revealAll(all, sessionKey: "a")
        #expect(w.hiddenCount(all, sessionKey: "a") == 0)
        #expect(w.hiddenCount(all, sessionKey: "b") == 160)
    }

    @Test func targetsAreAlwaysIncluded() {
        var w = ChatRenderWindow()
        let all = rows(300)
        let anchored = w.visible(all, sessionKey: "s", including: "m100")
        #expect(anchored.first?.id == "m96")
        w.include("m50", in: all, sessionKey: "s")
        #expect(w.visible(all, sessionKey: "s").first?.id == "m46")
        w.include("missing", in: all, sessionKey: "s")
        #expect(w.visible(all, sessionKey: "s").first?.id == "m46")
    }
}
