// Stress fixtures and DemoHub.LongReplyScript are DEBUG-only, and release CI runs tests with -O.
#if DEBUG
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

    @Test("--demo-stress-code puts 300- and 1,500-line blocks near the end and streams a code-heavy reply")
    func hugeCodeFixtures() {
        let config = DemoHub.Configuration.fromProcessArguments(["app", "--demo", "--demo-stress-code"])
        #expect(config.hugeCodeBlocks)
        #expect(config.enableStressDataset)
        #expect(!DemoHub.Configuration.fromProcessArguments(["app", "--demo"]).hugeCodeBlocks)

        let base = HappyClawStressFixtures.richMessages(chatJid: "web:w#agent:s", count: 120)
        let messages = HappyClawStressFixtures.withHugeCodeBlocks(base)
        #expect(messages.map(\.id) == base.map(\.id))
        func codeLines(_ content: String) -> Int {
            let lines = content.components(separatedBy: "\n")
            guard let open = lines.firstIndex(where: { $0.hasPrefix("```") }),
                  let close = lines[(open + 1)...].firstIndex(where: { $0.hasPrefix("```") }) else { return 0 }
            return close - open - 1
        }
        let huge = messages.suffix(20).filter(\.isFromMe).map { codeLines($0.content) }
        #expect(huge.contains(300))
        #expect(huge.contains(1_500))
        #expect(zip(base, messages).allSatisfy { old, new in new.isFromMe || old.content == new.content })
        // Only replies are rewritten; a session too short to hold them is left alone.
        let empty: [ChatMessage] = []
        let rewrittenEmpty = HappyClawStressFixtures.withHugeCodeBlocks(empty)
        #expect(rewrittenEmpty.isEmpty)
        #expect(codeLines(HappyClawStressFixtures.hugeCodeFence(1, lines: 7)) == 7)
        #expect(HappyClawStressFixtures.hugeCodeFence(1, lines: 7).components(separatedBy: "\n").contains { $0.count > 120 })

        let script = DemoHub.LongReplyScript.make(seed: 3, hugeCode: true)
        #expect(codeLines(script.text) == 400)
        #expect(DemoHub.LongReplyScript.tokens(of: script.text).joined() == script.text)
        #expect(script.toolCallOffsets.count == 1)
    }
}
#endif
