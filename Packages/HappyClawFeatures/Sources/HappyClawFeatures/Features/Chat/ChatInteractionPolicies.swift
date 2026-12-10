import Foundation
import HappyClawCore
import HappyClawKit

// MARK: - #7 macOS .hiddenTitleBar Traffic-Light Clearance Policy

/// Deterministic clearance insets for macOS `.windowStyle(.hiddenTitleBar)` shells
/// so window traffic-light controls never collide with sidebar search bars or collapsed detail toolbars.
public enum HCMacTitleBarInsetPolicy {
    /// Minimum top inset above the sidebar search bar so traffic lights (x: 12...78, y: 8...26) stay clear.
    public static let sidebarTopClearance: CGFloat = 34
    /// Horizontal leading inset applied to detail-column headers when the sidebar is collapsed (`.detailOnly`).
    public static let collapsedDetailLeadingClearance: CGFloat = 78

    public static func detailLeadingInset(isSidebarCollapsed: Bool) -> CGFloat {
        isSidebarCollapsed ? collapsedDetailLeadingClearance : 0
    }
}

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
            let label: String
            if totalMs > 0 {
                label = "已执行 \(toolCount) 步 · \(formatDuration(totalMs))"
            } else {
                label = "已执行 \(toolCount) 步"
            }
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
                parts.append("\(toolCount) 步工具执行")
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
    public static let horizontalDominanceRatio: CGFloat = 1.5
    public static let activationDistance: CGFloat = 10
    public static let triggerThreshold: CGFloat = -48
    public static let maxDragOffset: CGFloat = -68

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
/// - Background `work_item` sessions are filtered from main conversation feeds unless searching.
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
            if item.isEnded {
                guard let endedDate = parseISO8601(item.endedAt ?? item.updatedAt) else { continue }
                if let personWroteAt, endedDate <= personWroteAt {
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

    /// Hides background `work_item` worker sessions from home conversation feeds unless actively searching.
    public static func shouldShowSessionInFeed(_ session: SessionInfo, isSearching: Bool) -> Bool {
        SessionFeedVisibility.isListed(session, isSearching: isSearching)
    }
}
