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

    /// A→B→A: the window pinned while reading A is keyed by A's session key, so keeping it across
    /// the switch mounts all of A's history again on return. The chat replaces it on every switch.
    @Test func sessionSwitchStartsFromTailPage() {
        let a = rows(300)
        var w = ChatRenderWindow()
        w.include("m0", in: a, sessionKey: "a")
        #expect(w.visible(a, sessionKey: "a").count == 300)
        #expect(w.visible(rows(80), sessionKey: "b").count == ChatRenderWindow.pageSize)
        w = ChatRenderWindow() // `onChange(of: activeSessionKey)`
        #expect(w.visible(a, sessionKey: "a").count == ChatRenderWindow.pageSize)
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
        w.include("m0", in: all, sessionKey: "a")
        #expect(w.hiddenCount(all, sessionKey: "a") == 0)
        #expect(w.hiddenCount(all, sessionKey: "b") == 160)
    }

    /// A network page lands above the window: only one more page is rendered, not all of it.
    @Test func revealAllRevealsOnePage() {
        var w = ChatRenderWindow()
        let all = rows(300)
        w.anchor(all, sessionKey: "s")
        w.revealAll(all, sessionKey: "s")
        #expect(w.visible(all, sessionKey: "s").count == 2 * ChatRenderWindow.pageSize)
    }

    @Test func collapsesOnlyPastMaxRendered() {
        var w = ChatRenderWindow()
        let all = rows(400)
        w.anchor(all, sessionKey: "s")
        w.revealOlder(all, sessionKey: "s") // 80 rows
        let collapsed1 = w.collapseToTail(all, sessionKey: "s")
        #expect(!collapsed1)
        w.revealOlder(all, sessionKey: "s"); w.revealOlder(all, sessionKey: "s") // 160 rows
        let collapsed2 = w.collapseToTail(all, sessionKey: "s")
        #expect(collapsed2)
        #expect(w.visible(all, sessionKey: "s").count == ChatRenderWindow.pageSize)
        #expect(w.visible(all, sessionKey: "s").last?.id == "m399")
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

@Suite("ChatRenderWindow edge cases")
struct ChatRenderWindowEdgeTests {
    @Test func removedStartRowKeepsRenderedCount() {
        var w = ChatRenderWindow()
        var all = rows(200)
        w.revealOlder(all, sessionKey: "s")
        let startId = w.visible(all, sessionKey: "s").first!.id
        all.removeAll { $0.id == startId }
        #expect(w.visible(all, sessionKey: "s").count == 2 * ChatRenderWindow.pageSize)
    }

    @Test func targetNearHeadClampsToZero() {
        let w = ChatRenderWindow()
        #expect(w.visible(rows(100), sessionKey: "s", including: "m2").first?.id == "m0")
    }

    @Test func includeThenRevealContinuesFromTarget() {
        var w = ChatRenderWindow()
        let all = rows(300)
        w.include("m200", in: all, sessionKey: "s")
        w.revealOlder(all, sessionKey: "s")
        #expect(w.visible(all, sessionKey: "s").first?.id == "m156")
    }

    /// 发送时尾部条数先 +1（乐观消息）再 -1（排队回执把它换成隐藏的跟进消息）：未固定的窗口
    /// 会先把顶行挤出、再把它插回顶部，停在底部的 LazyVStack 因此跳到顶部。固定后顶行不动。
    @Test func anchoredWindowKeepsTopRowWhileTailCountFluctuates() {
        let history = rows(100)
        var unanchored = ChatRenderWindow()
        let sent = history + [Row(id: "pending")]
        #expect(unanchored.visible(history, sessionKey: "s").first?.id == "m60")
        #expect(unanchored.visible(sent, sessionKey: "s").first?.id == "m61") // 复现：顶行被挤出
        #expect(unanchored.visible(history, sessionKey: "s").first?.id == "m60") // 又插回顶部

        var w = ChatRenderWindow()
        w.anchor(history, sessionKey: "s")
        #expect(w.visible(history, sessionKey: "s").first?.id == "m60")
        #expect(w.visible(sent, sessionKey: "s").first?.id == "m60")
        #expect(w.visible(sent, sessionKey: "s").last?.id == "pending")
        #expect(w.visible(history + [Row(id: "server-id")], sessionKey: "s").first?.id == "m60")
        #expect(w.visible(history, sessionKey: "s").first?.id == "m60")
        unanchored = w
        unanchored.anchor(sent, sessionKey: "s") // 已固定：再次调用不变
        #expect(unanchored == w)
    }

    @Test func anchorIsPerSessionAndSkipsEmpty() {
        var w = ChatRenderWindow()
        w.anchor([Row](), sessionKey: "s")
        #expect(w == ChatRenderWindow())
        w.anchor(rows(10), sessionKey: "s")
        #expect(w.visible(rows(30), sessionKey: "s").count == 30)
        w.anchor(rows(80), sessionKey: "t")
        #expect(w.visible(rows(81), sessionKey: "t").first?.id == "m40")
    }
}
