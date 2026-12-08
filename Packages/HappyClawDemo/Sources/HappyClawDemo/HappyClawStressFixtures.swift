#if DEBUG
import Foundation
import HappyClawKit

/// Large deterministic datasets for scroll-performance measurement (`--demo-stress`).
/// Compiled under `#if DEBUG` only (RFC-0001 #81).
/// Shapes mirror long real sessions: alternating user prompts (some long enough to fold) and
/// assistant replies with long CJK paragraphs, lists, inline code, 25-line fenced code blocks
/// in several languages, 6-row tables and blockquotes, plus a long session feed.
public enum HappyClawStressFixtures {
    public static let defaultMessageCount = 360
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
        if index % 12 == 0 {
            // Long enough to fold in the bubble.
            let body = (0..<6).map { line in
                "第 \(line + 1) 点：\(topics[(index + line) % topics.count]) 这部分在长会话里滑动时有明显掉帧，"
                    + "尤其是带 `代码块` 和表格的回复，请对照 **修复前后** 的数字逐项确认，不要只看感觉。"
            }
            return "第 \(index) 条：\n\n" + body.joined(separator: "\n")
        }
        if index % 4 == 0 {
            return "第 \(index) 条：请把 `ChatFeatureView` 里的滚动卡顿再排查一遍，并给出前后数字。顺便确认 **长会话** 下 Markdown 是否会重复解析，列表是否稳定。"
        }
        return "第 \(index) 条：继续，\(topics[index % topics.count]) 这部分再看一下。"
    }

    private static let languages = ["swift", "typescript", "python", "go", "rust"]

    private static func paragraph(_ index: Int, _ salt: Int) -> String {
        let topic = topics[(index + salt) % topics.count]
        return "关于 **\(topic)**：在 \(index % 9 + 2) 台设备上复现后发现，"
            + "`LazyVStack` 在快速滑动时会频繁回收和重建行，每次重建都要重新排版长段落、重新解析内联 Markdown，"
            + "如果某一行同时包含 *斜体*、`行内代码` 和 [链接](https://example.com/issues/\(index)) 这样的混合内容，"
            + "排版成本还会叠加。我们先把可复用的解析结果按内容缓存，再确认滚动期间不会触发额外的状态写入，"
            + "最后对比 hitch 时长和每秒的 body 求值次数，确保改动确实有效而不是噪声。"
    }

    private static func codeBlock(_ index: Int) -> String {
        let language = languages[index % languages.count]
        let lines = (0..<25).map { line in
            "    let value\(line) = compute(input: \(index * 31 + line), scale: \(line % 7 + 1)) // step \(line)"
        }
        return "```\(language)\nfunc render\(index)(context: RenderContext) -> Output {\n"
            + lines.joined(separator: "\n")
            + "\n    return Output(values: [value0, value24])\n}\n```"
    }

    private static func table(_ index: Int) -> String {
        var rows = ["| 指标 | 修复前 | 修复后 | 备注 |", "| --- | --- | --- | --- |"]
        let names = ["hitch ratio", "最大卡顿", "body 求值", "主线程占用", "内存峰值", "首帧耗时"]
        for (row, name) in names.enumerated() {
            rows.append("| \(name) | \(index % 40 + row * 3 + 10) | \(index % 9 + row + 1) | 第 \(row + 1) 项 `ok` |")
        }
        return rows.joined(separator: "\n")
    }

    private static func assistantContent(_ index: Int) -> String {
        var parts: [String] = []
        parts.append("### 第 \(index) 轮结论")
        parts.append(paragraph(index, 0))
        parts.append("""
        - 首屏只渲染可见行，`LazyVStack` 复用正常
        - 解析结果按内容缓存，避免 *每次刷新* 都重算
        - 参考 [文档](https://example.com/docs/\(index)) 与 `Sources/App/File\(index).swift`
        """)
        if index % 2 == 1 {
            parts.append(codeBlock(index))
        }
        if index % 3 == 0 {
            parts.append(table(index))
        }
        if index % 5 == 0 {
            parts.append("> 注意：\(topics[index % topics.count]) 的结论只在 Release 构建下成立，Debug 构建的数字偏高。")
            parts.append("""
            1. 先复现并录制基线
            2. 定位热点函数
            3. 修复后在相同条件下复测
            """)
        }
        parts.append(paragraph(index, 3))
        parts.append("下一步：继续验证第 \(index + 1) 轮。")
        return parts.joined(separator: "\n\n")
    }
}
#endif
