import Foundation
import HappyClawCore
import HappyClawKit

// MARK: - #8 Claude-Style Collapsible Tool Trace Summary Policy

/// Determines when a settled turn's tool trace collapses into a single compact summary pill
/// (e.g. `已执行 4 步 · 3.2s`) vs. staying live during streaming.
public enum HCToolTraceSummaryPolicy {
    public static let compactCollapseToolThreshold = 3

    public struct Summary: Equatable, Sendable {
        public let isCompactPill: Bool
        public let toolStepCount: Int
        public let totalDurationMs: Int
        public let label: String
    }

    public static func summarize(
        steps: [StreamingStep],
        thinkingDurationMs: Int?,
        isStreaming: Bool
    ) -> Summary {
        let thinkingSteps = steps.filter { $0.kind == .thinking }
        let toolSteps = steps.filter { $0.kind != .thinking }
        let toolCount = toolSteps.count
        let resolvedThinkingMs = thinkingDurationMs ?? thinkingSteps.compactMap(\.durationMs).reduce(0, +)
        let toolMs = toolSteps.compactMap(\.durationMs).reduce(0, +)
        let totalMs = max(0, resolvedThinkingMs) + max(0, toolMs)

        if !isStreaming && toolCount >= compactCollapseToolThreshold {
            let did = HCToolActivityDescriber.describe(toolSteps) ?? "已执行 \(toolCount) 步"
            let label = totalMs > 0 ? "\(did) · \(formatDuration(totalMs))" : did
            return Summary(isCompactPill: true, toolStepCount: toolCount, totalDurationMs: totalMs, label: label)
        }

        if !steps.isEmpty {
            var parts: [String] = []
            if !thinkingSteps.isEmpty {
                if resolvedThinkingMs > 0 {
                    parts.append("思考 \(formatDuration(resolvedThinkingMs))")
                } else {
                    parts.append("思考过程")
                }
            }
            if toolCount > 0 {
                parts.append(HCToolActivityDescriber.describe(toolSteps) ?? "\(toolCount) 步工具执行")
            }
            return Summary(
                isCompactPill: false,
                toolStepCount: toolCount,
                totalDurationMs: totalMs,
                label: parts.joined(separator: " · ")
            )
        }

        return Summary(isCompactPill: false, toolStepCount: 0, totalDurationMs: 0, label: "查看思考与执行过程")
    }

    public static func formatDuration(_ ms: Int) -> String {
        if ms < 1000 { return "\(ms)ms" }
        let seconds = Double(ms) / 1000.0
        if seconds < 60 { return String(format: "%.1fs", seconds) }
        let mins = Int(seconds) / 60
        let rem = Int(seconds) % 60
        return "\(mins)m\(rem)s"
    }
}

// MARK: - #9 Telegram-Style Swipe-Left-to-Quote Gesture Policy

/// Pure math policy for horizontal-only swipe-left-to-quote gesture so vertical 120Hz scrolling
/// and iOS edge-back swipes are never hijacked.
public enum HCSwipeToQuotePolicy {
    /// Require at least a 2:1 horizontal-to-vertical ratio (~26.6° cone) so one-handed thumb
    /// vertical flings that arc slightly left never hijack vertical list scrolling.
    public static let horizontalDominanceRatio: CGFloat = 2.0
    /// Minimum leftward travel before swipe-to-quote can engage. UIKit's pan hysteresis (~10 pt
    /// radial) intersected with the 2:1 cone yields a minimum |dx| of sqrt(80) ≈ 8.94 pt, so 8 pt
    /// rejects micro-jitters and diagonal thumb arcs while still engaging deliberate slow swipes.
    public static let activationDistance: CGFloat = 8
    public static let triggerThreshold: CGFloat = -48
    public static let maxDragOffset: CGFloat = -68

    /// `shouldEngage(translation:)`, unless the drag started in a sideways-scrolling area of the
    /// row (`excluded`, in the row's coordinate space): that drag scrolls it instead.
    public static func shouldEngage(translation: CGSize, startLocation: CGPoint, excluded: [CGRect]) -> Bool {
        !excluded.contains { $0.contains(startLocation) } && shouldEngage(translation: translation)
    }

    public static func shouldEngage(translation: CGSize) -> Bool {
        translation.width < -activationDistance
            && abs(translation.width) > abs(translation.height) * horizontalDominanceRatio
    }

    /// Applies rubber-band damping past the trigger threshold.
    public static func dampedOffset(for translationX: CGFloat) -> CGFloat {
        guard translationX < 0 else { return 0 }
        if translationX >= triggerThreshold {
            return translationX
        }
        let excess = translationX - triggerThreshold // negative
        let damped = triggerThreshold + excess * 0.35
        return max(maxDragOffset, damped)
    }

    public static func progress(for offset: CGFloat) -> Double {
        guard offset < 0 else { return 0 }
        return min(1.0, Double(abs(offset) / abs(triggerThreshold)))
    }

    public static func didReachTrigger(offset: CGFloat) -> Bool {
        offset <= triggerThreshold
    }

    /// A quick flick quotes even when the finger lifts short of the trigger:
    /// past half the threshold, the projected end translation decides.
    public static func shouldQuoteOnRelease(offset: CGFloat, predictedEndTranslationX: CGFloat) -> Bool {
        if didReachTrigger(offset: offset) { return true }
        guard offset <= triggerThreshold / 2 else { return false }
        return didReachTrigger(offset: dampedOffset(for: predictedEndTranslationX))
    }

    /// Where a finger lifted at this speed would have come to rest.
    public static func predictedEnd(translationX: CGFloat, velocityX: CGFloat) -> CGFloat {
        translationX + velocityX * 0.25
    }

    /// Normalised initial velocity for the spring that returns the row from
    /// `offset` to 0, so the release continues the finger's motion (M5).
    public static func releaseVelocity(offset: CGFloat, translationX: CGFloat, velocityX: CGFloat) -> Double {
        guard offset < -0.5, translationX < 0 else { return 0 }
        // Velocity in offset space: damping scales finger movement past the trigger.
        let ratio = translationX < triggerThreshold ? 0.35 : 1.0
        let offsetVelocity = velocityX * ratio
        // Progress runs 0 -> 1 as offset goes offset -> 0.
        let normalised = Double(-offsetVelocity / offset)
        return min(max(normalised, -20), 20)
    }
}

// MARK: - #10 Multi-Task Delegated Work Items Policy (1:1 with HappyClaw Web multitask.ts)

/// Mirrors `web/src/lib/multitask.ts`:
/// - Open delegated work items always appear in their originating session's bottom strip.
/// - Ended delegated work items remain visible until the person sends a newer message in that session.
/// - Background `work_item` sessions fold under their parent in the conversation feed
///   (`WorkItemSessionFolding`); the workspace directory view still hides them unless searching.
public enum HCMultiTaskDelegationPolicy {
    private static let syntheticSourceKinds: Set<String> = [
        "work_item_input",
        "automation_prompt",
    ]

    private static let fractionalISOStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let standardISOStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    public static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        if let d = try? fractionalISOStyle.parse(raw) { return d }
        return try? standardISOStyle.parse(raw)
    }

    /// Timestamp of the last genuine human message in a session transcript (`nil` when none).
    public static func lastPersonMessageAt(in messages: [ChatMessage]) -> Date? {
        for message in messages.reversed() {
            if message.isFromMe || message.sender == "__system__" {
                continue
            }
            if let sourceKind = message.sourceKind, syntheticSourceKinds.contains(sourceKind) {
                continue
            }
            if let date = parseISO8601(message.timestamp) {
                return date
            }
        }
        return nil
    }

    /// Filters and orders delegated work items belonging to `sessionId`.
    public static func sessionDelegations(
        items: [WorkItem],
        sessionId: String,
        personWroteAt: Date?
    ) -> [WorkItem] {
        var shown: [WorkItem] = []
        for item in items {
            guard item.isDelegated, item.originAgentId == sessionId else { continue }
            if WorkItemPolicy.isEnded(item) {
                guard let endedDate = parseISO8601(item.endedAt ?? item.updatedAt) else { continue }
                // Compare scalar `timeIntervalSinceReferenceDate` to avoid Xcode 27.2 weak `Date.<=` imports.
                if let personWroteAt,
                   endedDate.timeIntervalSinceReferenceDate <= personWroteAt.timeIntervalSinceReferenceDate {
                    continue
                }
            }
            shown.append(item)
        }
        return shown.sorted { lhs, rhs in
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            return lhs.id < rhs.id
        }
    }

    /// The workspace directory view hides background `work_item` worker sessions unless searching.
    /// (The conversation feed lists them, folded under their parent: `WorkItemSessionFolding`.)
    public static func shouldShowSessionInFeed(_ session: SessionInfo, isSearching: Bool) -> Bool {
        isSearching || !SessionFeedVisibility.isWorkItem(session)
    }

    /// Maximum items for which the bottom delegation strip opens expanded automatically.
    /// Beyond this count (or when every item has already ended) the strip starts collapsed
    /// so it never crowds out the conversation transcript.
    public static let autoExpandItemLimit = 2

    /// Whether the delegation strip should start expanded when entering a session.
    public static func shouldDefaultExpand(items: [WorkItem]) -> Bool {
        guard !items.isEmpty, items.count <= autoExpandItemLimit else { return false }
        return items.contains { !WorkItemPolicy.isEnded($0) }
    }

    /// Compact summary badge text shown in the strip header regardless of collapse state.
    public static func stripSummaryText(items: [WorkItem]) -> String? {
        guard !items.isEmpty else { return nil }
        let openCount = items.filter { !WorkItemPolicy.isEnded($0) }.count
        let endedCount = items.count - openCount
        if openCount > 0 && endedCount > 0 {
            return "\(openCount) 个进行中 · \(endedCount) 个已结束"
        }
        if openCount > 0 {
            return "\(openCount) 个进行中"
        }
        return "\(endedCount) 个已结束"
    }

    /// Orders open items ahead of ended ones for display inside the bounded scroll strip,
    /// keeping the original `seq`/`id` order within each group.
    public static func orderedForStripDisplay(_ items: [WorkItem]) -> [WorkItem] {
        var open: [WorkItem] = []
        var ended: [WorkItem] = []
        for item in items {
            if WorkItemPolicy.isEnded(item) {
                ended.append(item)
            } else {
                open.append(item)
            }
        }
        return open + ended
    }
}


// MARK: - What a tool group did (Hermex: "Tool groups say what they did")

/// Turns a run of tool steps into a short phrase such as `读取 3 个文件、运行 2 条命令`.
/// Up to three kinds, most frequent first; nil when no step is a recognisable tool.
public enum HCToolActivityDescriber {
    public enum Kind: Int, CaseIterable {
        case read, search, edit, command, web, plan, agent, mcp, other

        public func phrase(_ n: Int) -> String {
            switch self {
            case .read: return "读取 \(n) 个文件"
            case .search: return "搜索 \(n) 次"
            case .edit: return "修改 \(n) 个文件"
            case .command: return "运行 \(n) 条命令"
            case .web: return "访问网页 \(n) 次"
            case .plan: return "更新计划 \(n) 次"
            case .agent: return "派出 \(n) 个子任务"
            case .mcp: return "调用 \(n) 个扩展工具"
            case .other: return "其他 \(n) 步"
            }
        }
    }

    /// Localized Chinese label for well-known plan/task tools (aligning with Web `describeToolName`).
    public static func toolDisplayTitle(for toolName: String?) -> String? {
        guard let toolName, !toolName.isEmpty else { return nil }
        switch toolName {
        case "TodoWrite": return "更新计划"
        case "TaskCreate": return "添加任务"
        case "TaskUpdate": return "更新计划"
        case "TaskList", "TaskGet": return "查看计划"
        default: return nil
        }
    }

    public static func isPlanTool(_ toolName: String?) -> Bool {
        guard let raw = toolName?.lowercased(), !raw.isEmpty else { return false }
        return raw == "todowrite" || raw == "taskcreate" || raw == "taskupdate" || raw == "tasklist" || raw == "taskget"
    }

    public static func kind(of step: StreamingStep) -> Kind? {
        guard step.kind == .tool || step.kind == .task else { return nil }
        if step.kind == .task { return .agent }
        let raw = (step.toolName ?? step.skillName ?? step.title ?? "").lowercased()
        if raw.hasPrefix("mcp__") || raw.contains("mcp") { return .mcp }
        if raw == "todowrite" || raw == "taskcreate" || raw == "taskupdate" || raw == "tasklist" || raw == "taskget" { return .plan }
        if raw.contains("bash") || raw.contains("shell") || raw.contains("terminal") || raw.contains("exec") { return .command }
        if raw.contains("edit") || raw.contains("write") || raw.contains("patch") || raw.contains("notebook") { return .edit }
        if raw.contains("grep") || raw.contains("glob") || raw.contains("search") { return raw.contains("web") ? .web : .search }
        if raw.contains("read") { return .read }
        if raw.contains("web") || raw.contains("fetch") || raw.contains("browser") { return .web }
        if raw.contains("agent") || raw.contains("workflow") || raw.contains("task") { return .agent }
        return .other
    }

    public static func describe(_ steps: [StreamingStep]) -> String? {
        var counts: [Kind: Int] = [:]
        for step in steps { if let k = kind(of: step) { counts[k, default: 0] += 1 } }
        guard !counts.isEmpty else { return nil }
        let ranked = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key.rawValue < $1.key.rawValue }
        let named = ranked.filter { $0.key != .other }
        var parts = named.prefix(3).map { $0.key.phrase($0.value) }
        let rest = ranked.reduce(0) { $0 + $1.value } - named.prefix(3).reduce(0) { $0 + $1.value }
        if rest > 0 { parts.append(Kind.other.phrase(rest)) }
        return parts.joined(separator: "、")
    }
}
