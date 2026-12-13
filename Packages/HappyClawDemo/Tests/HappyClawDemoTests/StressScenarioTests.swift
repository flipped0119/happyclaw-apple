import Foundation
import HappyClawKit
import Testing
@testable import HappyClawDemo

/// The freeze-hunting demo inputs (`--demo-stress-rich`, `--demo-long-reply`, `--demo-autostream`).
@Suite("HappyClawDemo · stress scenarios")
struct StressScenarioTests {
    @Test("Launch arguments select the rich data set, long replies and the auto stream, clamped")
    func parsesStressArguments() {
        let config = DemoHub.Configuration.fromProcessArguments([
            "app", "--demo", "--demo-stress-rich", "--demo-stress-count=9000", "--demo-long-reply",
            "--demo-autostream=4", "--demo-autostream-turns=50", "--demo-token-ms=0",
        ])
        #expect(config.enableStressDataset)
        #expect(config.richStress)
        #expect(config.longReplies)
        #expect(config.stressMessageCount == 5_000)
        #expect(config.autoStreamDelaySeconds == 4)
        #expect(config.autoStreamTurns == 20)
        #expect(config.streamTokenIntervalMs == 1)

        let plain = DemoHub.Configuration.fromProcessArguments(["app", "--demo", "--demo-stress-count=abc"])
        #expect(!plain.enableStressDataset)
        #expect(!plain.richStress)
        #expect(plain.autoStreamDelaySeconds == nil)
        #expect(plain.stressMessageCount == 360)
    }

    @Test("Rich fixtures hold long Markdown, big code blocks, CJK, traces and attachments")
    func richFixturesAreHeavy() {
        let messages = HappyClawStressFixtures.richMessages(chatJid: "web:w#agent:s", count: 600)
        #expect(messages.count == 600)
        #expect(Set(messages.map(\.id)).count == 600)
        let replies = messages.filter(\.isFromMe)
        #expect(replies.contains { $0.content.count >= 20_000 })
        #expect(replies.contains { $0.content.components(separatedBy: "\n").count >= 300 })
        #expect(replies.contains { $0.content.contains("|") && $0.content.contains("```") })
        #expect(messages.contains { ($0.steps?.count ?? 0) >= 10 })
        #expect(messages.contains { !($0.attachments ?? []).isEmpty })
        #expect(HappyClawStressFixtures.richMessages(chatJid: "x", count: 0).isEmpty)
    }

    @Test("A long reply streams in small tokens that rebuild the text exactly")
    func longReplyTokensRebuildText() {
        let script = DemoHub.LongReplyScript.make(seed: 3)
        #expect(script.text.count > 10_000)
        #expect(!script.toolCallOffsets.isEmpty)
        #expect(script.toolCallOffsets == script.toolCallOffsets.sorted())
        let tokens = DemoHub.LongReplyScript.tokens(of: script.text)
        #expect(tokens.joined() == script.text)
        #expect(tokens.dropLast().allSatisfy { (2...6).contains($0.count) })
        #expect(DemoHub.LongReplyScript.tokens(of: "").isEmpty)
    }
}
