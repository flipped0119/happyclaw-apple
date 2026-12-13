#if DEBUG
import Foundation
import HappyClawKit

/// Heavier, more varied stress content (`--demo-stress-rich`) for freeze hunting: headings,
/// nested and task lists, wide tables, several code blocks per reply (every tenth one 320+ lines),
/// inline code, links, workspace images, 20k+ character replies, CJK prose, traces with dozens of
/// steps and image attachments on user prompts. Deterministic, `#if DEBUG` only.
extension HappyClawStressFixtures {
    /// Launch-argument knobs read by `DemoHub.Configuration.fromProcessArguments`.
    public struct Scenario: Sendable, Equatable {
        /// Messages in the primary stress session (`--demo-stress-count=N`, 1…5000).
        public var messageCount: Int
        /// Rich generator instead of the 360-message baseline shapes (`--demo-stress-rich`).
        public var rich: Bool

        public init(messageCount: Int = HappyClawStressFixtures.defaultMessageCount, rich: Bool = false) {
            self.messageCount = min(max(1, messageCount), 5_000)
            self.rich = rich
        }
    }

    /// Chronological rich messages for one session.
    public static func richMessages(chatJid: String, count: Int, salt: Int = 0) -> [ChatMessage] {
        guard count > 0 else { return [] }
        var result: [ChatMessage] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let isAssistant = index % 2 == 1
            let id = salt == 0 ? "stress-m\(index)" : "stress-s\(salt)-m\(index)"
            let steps = isAssistant && index % 3 == 0 ? traceSteps(index) : nil
            result.append(ChatMessage(
                id: id,
                chatJid: chatJid,
                sender: isAssistant ? "happyclaw" : "demo-user-01",
                senderName: isAssistant ? "HappyClaw" : "我",
                content: isAssistant ? richAssistantContent(index + salt) : richUserContent(index + salt),
                timestamp: richISO(minutesBefore: (count - index) * 2),
                isFromMe: isAssistant,
                turnId: steps == nil ? nil : "stress-turn-\(salt)-\(index)",
                hasTrace: steps == nil ? nil : true,
                sourceKind: isAssistant ? "sdk_final" : nil,
                steps: steps,
                attachments: !isAssistant && index % 14 == 0 ? [sampleAttachment(index)] : nil
            ))
        }
        return result
    }

    private static let richBaseDate = Date(timeIntervalSince1970: 1_796_000_000)

    /// One format style for every fixture: a new `ISO8601DateFormatter` per message cost 260 ms
    /// of the stress launch, which then showed up as an app hang that is not the app's.
    private static let richISOStyle = Date.ISO8601FormatStyle()

    private static func richISO(minutesBefore minutes: Int) -> String {
        richISOStyle.format(richBaseDate.addingTimeInterval(TimeInterval(-minutes * 60)))
    }

    /// 40×24 two-colour PNG.
    static let samplePNGBase64 = "iVBORw0KGgoAAAANSUhEUgAAACgAAAAYCAIAAAAH5iiXAAAALUlEQVR42mO4WR5ONhLpaSIbMYxaPGrxqMWjFo9aPGrxqMWjFo9aPGrx8LEYAL6rOSzgsh4SAAAAAElFTkSuQmCC"

    private static func sampleAttachment(_ index: Int) -> MessageAttachment {
        MessageAttachment(type: "image", data: samplePNGBase64, mimeType: "image/png", name: "截图-\(index).png")
    }

    private static let richTopics = [
        "滚动卡死", "流式渲染", "会话切换", "历史分页", "代码高亮",
        "表格排版", "长消息折叠", "图片预览", "思考轨迹", "附件上传",
    ]

    private static func richUserContent(_ index: Int) -> String {
        let topic = richTopics[index % richTopics.count]
        if index % 10 == 0 {
            let lines = (0..<12).map { "\($0 + 1). \(topic)：在 `Sources/Chat/Row\($0).swift` 第 \($0 * 17 + 3) 行附近复现，附日志与截图。" }
            return "第 \(index) 条（长提问）：\n\n" + lines.joined(separator: "\n")
        }
        return "第 \(index) 条：\(topic) 再查一遍，给出 **前后数字**，顺便看看 `HCPerf` 的打点。"
    }

    static func richAssistantContent(_ index: Int) -> String {
        if index % 25 == 1 { return veryLongReply(index) }
        var parts: [String] = []
        let topic = richTopics[index % richTopics.count]
        parts.append("# 第 \(index) 轮：\(topic)")
        parts.append(cjkParagraph(index, 0))
        parts.append("## 现象")
        parts.append(nestedList(index))
        parts.append("## 定位")
        parts.append(codeFence(index, lines: index % 10 == 3 ? 320 : 18 + index % 12))
        parts.append(cjkParagraph(index, 1))
        parts.append(codeFence(index + 1, lines: 12))
        if index % 4 == 1 { parts.append(wideTable(index)) }
        if index % 6 == 1 {
            parts.append("![调用栈示意](docs/stress/flame-\(index % 5).png)")
            parts.append("参考 [Instruments 文档](https://developer.apple.com/documentation/xcode/\(index)) 与 [Issue #\(index)](https://example.com/issues/\(index))。")
        }
        parts.append("### 任务清单")
        parts.append("- [x] 录制基线 `xctrace`\n- [x] 定位 `\(topic)` 热点\n- [ ] 修复后复测\n- [ ] 补回归测试")
        parts.append(codeFence(index + 2, lines: 6))
        parts.append("> 结论：\(topic) 的主因在主线程同步工作，详见上面的代码块与表格。")
        return parts.joined(separator: "\n\n")
    }

    private static func cjkParagraph(_ index: Int, _ salt: Int) -> String {
        let topic = richTopics[(index + salt) % richTopics.count]
        return "关于**\(topic)**：用户在长会话里快速上下滑动时，主线程会周期性地停顿 300～900 毫秒。"
            + "我们在 `ChatCollectionListCoordinator` 与 `MarkdownReader` 上加了区间打点，发现每次停顿都伴随一次"
            + "整表快照应用和多个可见行的重新排版；其中包含 *斜体*、`行内代码`、[链接](https://example.com/\(index)) 与"
            + "中英文混排（English words mixed in 中文句子）的段落，排版成本最高。第 \(index) 轮复测时，"
            + "我们对比了修复前后的卡顿次数、最长卡顿和主线程热点函数，确认改动有效而不是噪声。"
    }

    private static func nestedList(_ index: Int) -> String {
        """
        - 第一层：\(richTopics[index % richTopics.count])
          - 第二层：滑动到第 \(index * 3) 行附近卡住
            - 第三层：`layoutSubviews` 里同步测量了 \(index % 9 + 4) 个单元格
            - 第三层：Markdown 重新解析 \(index % 5 + 1) 次
          - 第二层：切换会话后首帧 \(index % 400 + 120)ms
        - 第一层：流式回复期间
          1. 每个 token 触发一次整页重算
          2. 代码块重新高亮
          3. 表格重新排版
        """
    }

    private static let richLanguages = ["swift", "typescript", "python", "go", "rust", "kotlin", "sql"]

    private static func codeFence(_ index: Int, lines: Int) -> String {
        let language = richLanguages[index % richLanguages.count]
        var body: [String] = ["// \(richTopics[index % richTopics.count]) — 第 \(index) 段", "func handle\(index)(_ input: Input) -> Output {"]
        for line in 0..<max(1, lines) {
            body.append("    let v\(line) = transform(input.items[\(line % 13)], factor: \(line % 7 + 1), label: \"步骤\(line)\") // `\(line)`")
        }
        body.append("    return Output(values: [v0])")
        body.append("}")
        return "```\(language)\n" + body.joined(separator: "\n") + "\n```"
    }

    private static func wideTable(_ index: Int) -> String {
        var rows = ["| 场景 | 卡顿次数 | 最长卡顿 | 主线程占用 | 备注 |", "| --- | ---: | ---: | ---: | --- |"]
        for row in 0..<8 {
            rows.append("| \(richTopics[(index + row) % richTopics.count]) | \(index % 20 + row) | \(row * 90 + 120)ms | \(row * 7 + 30)% | `case \(row)` 与 **备注** |")
        }
        return rows.joined(separator: "\n")
    }

    /// 20k+ characters: many sections, each with prose, a list and code.
    private static func veryLongReply(_ index: Int) -> String {
        var parts = ["# 超长回复 \(index)：完整排查记录"]
        for section in 0..<26 {
            parts.append("## 第 \(section + 1) 节")
            parts.append(cjkParagraph(index + section, section))
            parts.append(cjkParagraph(index + section, section + 3))
            parts.append("- 观察 \(section)：`row\(section)` 高度变化\n- 观察 \(section + 1)：快照应用 \(section * 3 + 8)ms")
            if section % 3 == 0 { parts.append(codeFence(index + section, lines: 24)) }
            if section % 5 == 0 { parts.append(wideTable(index + section)) }
        }
        return parts.joined(separator: "\n\n")
    }

    /// A finished trace with thinking, tool calls (some failed), commentary and a sub-task.
    static func traceSteps(_ index: Int) -> [StreamingStep] {
        let base = richBaseDate.timeIntervalSince1970 * 1000 - Double(index) * 60_000
        var steps: [StreamingStep] = [
            StreamingStep(id: "st-\(index)-think", kind: .thinking, at: base, endedAt: base + 2_400, status: .done,
                          text: "先确认卡顿发生在哪个阶段：快照应用、行配置还是 Markdown 解析。", title: "定位卡顿阶段", durationMs: 2_400),
        ]
        let toolCount = 24 + index % 24
        for step in 0..<toolCount {
            let at = base + 2_500 + Double(step) * 900
            let failed = step % 11 == 7
            steps.append(StreamingStep(
                id: "st-\(index)-tool-\(step)", kind: .tool, at: at, endedAt: at + 700,
                status: failed ? .error : .done, toolUseId: "tu-\(index)-\(step)",
                toolName: ["Read", "Grep", "Bash", "Edit", "workspace_memory_search"][step % 5],
                summary: "检查 Sources/Chat/File\(step).swift 第 \(step * 13) 行",
                resultPreview: failed ? "命令失败：exit 1" : "找到 \(step % 6 + 1) 处匹配",
                resultFacts: StepResultFacts(lines: step * 3 + 1, files: step % 4 + 1)
            ))
        }
        return steps
    }
}
#endif
