import Foundation
import Testing
import HappyClawCore
import HappyClawKit

struct HCTerminalOutputTests {
    @Test func sanitize() {
        let esc = "\u{1B}"
        let st = esc + "\\"
        let cases: [(String, String, Int)] = [
            ("", "", 0), ("普通 👩‍💻", "普通 👩‍💻", 1), ("a\n", "a\n", 1),
            ("a\n\n", "a\n\n", 2), ("\n", "\n", 1), ("\n\n", "\n\n", 2),
            ("\(esc)[1;32m绿\(esc)[0m\(esc)[?25l\(esc)[2K", "绿", 1),
            ("\(esc)]0;title\u{7}a\(esc)]8;;url\(st)b\(esc)]8;;\(st)", "ab", 1),
            ("\(esc)P1\n2\(st)\(esc)X3\(st)\(esc)^4\(st)\(esc)_5\(st)", "", 0),
            ("\(esc)(B\(esc))0\(esc)*a\(esc)+1\(esc)M\(esc)=\(esc)>x", "x", 1),
            ("\(esc)(%5clean", "clean", 1),
            ("a\r\nb\r\n", "a\nb\n", 2), ("\r\r", "", 0),
            ("10%\r50%\r100%\r\r\nx\ry\r\r", "100%\ny", 2),
            ("\r进度\r\n\r\n完成🙂\r", "进度\n\n完成🙂", 3),
            ("hello\(esc)[31", "hello", 1),
            ("hello\(esc)]0;unterminated title", "hello", 1),
            ("\(esc)[31你好", "你好", 1),
            ("\(esc)你好", "你好", 1),
            ("\(esc) 你好", "你好", 1),
            ("a\u{0}\u{7}\u{8}\u{7F}\u{85}b\tc\nd", "ab\tc\nd", 2),
            ("\u{9B}31mred\u{9B}0m", "red", 1)
        ]
        for (raw, text, lines) in cases {
            let result = HCTerminalOutputSanitizer.sanitize(raw)
            #expect(result.text == text)
            #expect(result.lineCount == lines)
        }
        // Client-side tail bound trims oversized input cleanly at a UTF-8 character boundary.
        let oversized = String(repeating: "你", count: 20) + "ok"
        let bounded = HCTerminalOutputSanitizer.sanitize(oversized, maxInputBytes: 8)
        #expect(bounded.text.hasSuffix("ok"))
        #expect(bounded.text.utf8.count <= 8)
        // Fingerprinting hashes only the bounded suffix so an unchanged tail yields the same digest.
        let oversizedWithDifferentHead = "PREFIX" + oversized
        #expect(HCTerminalOutputSanitizer.fingerprint(oversized, maxInputBytes: 8)
            == HCTerminalOutputSanitizer.fingerprint(oversizedWithDifferentHead, maxInputBytes: 8))
    }

    @Test func quiet() {
        for seconds in [59.99, -1, .infinity, .nan] {
            #expect(HCTerminalOutputPolicy.formatQuietDuration(quietSeconds: seconds) == nil)
        }
        for (seconds, suffix) in [(60.0, "1m"), (300, "5m"), (3600, "1h"), (7200, "2h"), (86400, "1d")] {
            #expect(HCTerminalOutputPolicy.formatQuietDuration(quietSeconds: seconds) == "已静默 \(suffix)")
        }
    }

    @Test func followAndRefresh() {
        var state = HCTerminalFollowState()
        state.scroll(distanceFromBottomPt: 80, userInitiated: false)
        #expect(state.isFollowingBottom)
        state.scroll(distanceFromBottomPt: .nan)
        state.scroll(distanceFromBottomPt: .infinity)
        #expect(state.isFollowingBottom)
        state.scroll(distanceFromBottomPt: 32)
        #expect(!state.isFollowingBottom)
        state.scroll(distanceFromBottomPt: 31.9)
        #expect(state.isFollowingBottom)
        state.scroll(distanceFromBottomPt: 100)
        state.jumpToBottom()
        #expect(state.isFollowingBottom && state.distanceFromBottomPt == 0)
        state.scroll(distanceFromBottomPt: -12)
        #expect(state.isFollowingBottom && state.distanceFromBottomPt == 0)
        let start = Date()
        state.observe(HCTerminalOutputSanitizer.sanitize("a"), at: start)
        state.observe(HCTerminalOutputSanitizer.sanitize("\u{1B}[31ma"), at: start.addingTimeInterval(60))
        #expect(state.lastOutputChangedAt == start)
        state.observe(HCTerminalOutputSanitizer.sanitize("b"), at: start.addingTimeInterval(80))
        #expect(state.lastOutputChangedAt == start.addingTimeInterval(80))
        state.beginRefresh(manual: false)
        #expect(!state.isManualRefreshing)
        state.beginRefresh(manual: true)
        #expect(state.isManualRefreshing)
        state.finishRefresh()
        #expect(!state.isManualRefreshing)
    }

    @Test(arguments: ["mcp_task", "mcp_search"])
    func mcp(type: String) {
        func title(_ raw: String, command: String? = nil) -> String {
            let task = SessionBackgroundTask(
                id: "t", taskType: type, title: raw, command: command,
                status: .running, startedAt: 0, updatedAt: 0
            )
            return UnifiedBackgroundWorkPolicy.makeUnifiedItem(from: task).title
        }
        #expect(UnifiedBackgroundWorkPolicy.sdkKindLabel(for: type) == "MCP 任务")
        #expect(UnifiedBackgroundWorkPolicy.sdkKindSymbolName(for: type) == "powerplug")
        #expect(title("") == "后台 MCP 任务")
        #expect(title("   ") == "后台 MCP 任务")
        #expect(title("自定义", command: "检索") == "自定义")
    }
}
