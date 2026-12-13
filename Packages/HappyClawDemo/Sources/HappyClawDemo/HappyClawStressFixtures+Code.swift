#if DEBUG
import Foundation
import HappyClawKit

/// Huge code blocks for freeze hunting (`--demo-stress-code`): replies that are mostly one fenced
/// block of 300 or 1,500 lines, with some lines far wider than a phone screen. Deterministic,
/// `#if DEBUG` only.
extension HappyClawStressFixtures {
    /// Line counts of the huge blocks, by distance of their reply from the end of the session.
    /// The newest screens hold them, so a reader (and `--demo-autoscroll`) flings past them at once.
    static let hugeCodeReplies: [(fromEnd: Int, lines: Int)] = [(1, 300), (5, 1_500), (9, 300), (15, 1_500)]

    /// `messages` with the assistant replies at `hugeCodeReplies` replaced by huge-code replies.
    public static func withHugeCodeBlocks(_ messages: [ChatMessage]) -> [ChatMessage] {
        var result = messages
        for (fromEnd, lines) in hugeCodeReplies {
            // The nearest assistant reply at or above that distance from the end.
            let start = result.count - fromEnd
            guard let index = stride(from: start, through: 0, by: -1).first(where: {
                result.indices.contains($0) && result[$0].isFromMe
            }) else { continue }
            result[index] = result[index].with { $0.content = hugeCodeReply(index, lines: lines) }
        }
        return result
    }

    /// A short intro, one huge fenced block and a short outro.
    public static func hugeCodeReply(_ index: Int, lines: Int) -> String {
        [
            "## 第 \(index) 轮：\(lines) 行的代码块",
            "下面是完整的实现，复制后可直接替换原文件。",
            hugeCodeFence(index, lines: lines),
            "以上代码共 \(lines) 行；滑过它时主线程不应卡顿。",
        ].joined(separator: "\n\n")
    }

    /// A Swift fence of exactly `lines` code lines; every seventh line is about 200 characters wide.
    public static func hugeCodeFence(_ index: Int, lines: Int) -> String {
        var body: [String] = []
        body.reserveCapacity(lines)
        for line in 0..<max(1, lines) {
            switch line % 7 {
            case 0:
                body.append("// 第 \(line) 行：\(richTopicName(index + line)) — 说明这一段在做什么，保持注释和代码一样宽")
            case 3:
                body.append("    let wide\(line) = Pipeline(stage: .measure, rows: rows\(line % 13), budgetMilliseconds: \(line % 50 + 16), label: \"一段很长的标签，用来撑出比手机屏幕宽得多的一行代码 #\(line)\", retries: \(line % 4))")
            default:
                body.append("    let v\(line) = transform(input.items[\(line % 13)], factor: \(line % 7 + 1)) // `\(line)`")
            }
        }
        return "```swift\n" + body.joined(separator: "\n") + "\n```"
    }

    private static func richTopicName(_ index: Int) -> String {
        ["滚动卡死", "流式渲染", "会话切换", "代码高亮", "长消息折叠"][index % 5]
    }
}
#endif
