import Foundation
import HappyClawKit

/// Large deterministic datasets for scroll-performance measurement (`--demo-stress`).
/// Shapes mirror long real sessions: alternating user prompts and assistant replies with
/// headings, lists, inline code, fenced code blocks and tables, plus a long session feed.
public enum HappyClawStressFixtures {
    public static let defaultMessageCount = 240
    public static let defaultSessionsPerWorkspace = 50

    private static let baseDate = Date(timeIntervalSince1970: 1_796_000_000)

    private static func iso(minutesBefore minutes: Int) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: baseDate.addingTimeInterval(TimeInterval(-minutes * 60)))
    }

    /// Chronological (oldest first) messages for one session.
    public static func messages(chatJid: String, count: Int = defaultMessageCount) -> [ChatMessage] {
        guard count > 0 else { return [] }
        var result: [ChatMessage] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let isAssistant = index % 2 == 1
            result.append(
                ChatMessage(
                    id: "stress-m\(index)",
                    chatJid: chatJid,
                    sender: isAssistant ? "happyclaw" : "demo-user-01",
                    senderName: isAssistant ? "HappyClaw" : "我",
                    content: isAssistant ? assistantContent(index) : userContent(index),
                    timestamp: iso(minutesBefore: (count - index) * 2),
                    isFromMe: isAssistant
                )
            )
        }
        return result
    }

    /// Sessions for one workspace, newest first, with a few pinned rows.
    public static func sessions(workspaceIndex: Int, count: Int = defaultSessionsPerWorkspace) -> [SessionInfo] {
        guard count > 0 else { return [] }
        return (0..<count).map { index in
            let age = index * 37 + workspaceIndex * 11
            return SessionInfo(
                id: "stress-\(workspaceIndex)-\(index)",
                name: "压测会话 \(workspaceIndex)-\(index) · \(topics[(index + workspaceIndex) % topics.count])",
                status: index % 9 == 0 ? "running" : "idle",
                createdAt: iso(minutesBefore: age + 600),
                lastActiveAt: iso(minutesBefore: age),
                pinnedAt: index < 2 && workspaceIndex == 0 ? iso(minutesBefore: index) : nil,
                lastMessagePreview: "第 \(index) 轮：\(topics[(index * 3 + workspaceIndex) % topics.count])，已完成 \(index % 7 + 1) 项检查"
            )
        }
    }

    private static let topics = [
        "滚动性能排查", "会话分页", "Markdown 渲染", "代码高亮", "网络重连",
        "推送通知", "主题配色", "语音输入", "文件预览", "自动化调度",
    ]

    private static func userContent(_ index: Int) -> String {
        if index % 10 == 0 {
            return "第 \(index) 条：请把 `ChatFeatureView` 里的滚动卡顿再排查一遍，并给出前后数字。顺便确认 **长会话** 下 Markdown 是否会重复解析，列表是否稳定。"
        }
        return "第 \(index) 条：继续，\(topics[index % topics.count]) 这部分再看一下。"
    }

    private static func assistantContent(_ index: Int) -> String {
        var parts: [String] = []
        parts.append("### 第 \(index) 轮结论")
        parts.append("已检查 **\(topics[index % topics.count])**，发现 `\(index % 5 + 2)` 处可以优化，见下方要点：")
        parts.append("""
        - 首屏只渲染可见行，`LazyVStack` 复用正常
        - 解析结果按内容缓存，避免 *每次刷新* 都重算
        - 参考 [文档](https://example.com/docs/\(index)) 与 `Sources/App/File\(index).swift`
        """)
        if index % 3 == 0 {
            parts.append("""
            ```swift
            struct Row\(index): View {
                let message: ChatMessage
                var body: some View {
                    Text(message.content)
                        .font(.body)
                        .padding(.vertical, \(index % 8 + 4))
                }
            }
            ```
            """)
        }
        if index % 7 == 0 {
            parts.append("""
            | 指标 | 修复前 | 修复后 |
            | --- | --- | --- |
            | hitch ratio | \(index % 40 + 10) ms/s | \(index % 9 + 1) ms/s |
            | 滚动耗时 | 1.\(index % 9) s | 0.\(index % 9) s |
            """)
        }
        parts.append("下一步：继续验证第 \(index + 1) 轮。")
        return parts.joined(separator: "\n\n")
    }
}
