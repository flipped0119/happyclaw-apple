import Foundation
import HappyClawCore
import OSLog
import QuartzCore

/// 交互耗时打点：从点击/切换到目标界面首帧可见（原则 M1、G3）。
///
/// - Instruments：`os_signpost` 区间，子系统 `io.happyclaw.interaction`，类别 `PointsOfInterest`。
/// - 多窗口隔离：活跃区间以 `(interaction, scope)` 为复合键，避免 iPad 台前调度或 macOS 多窗口之间互相取消或串采样。
/// - 悬挂保护：超过 `maxAgeSeconds` 的陈旧区间在 `end` 时作为 `"expired"` 丢弃，不污染 `lastCompletedDurationMs`。
/// - 日志：每次有效结束写一条 notice，便于在模拟器上用
///   `log show --predicate 'subsystem == "io.happyclaw.interaction"'` 汇总。
@MainActor
public enum HCInteractionTiming {
    public enum Interaction: String, CaseIterable, Sendable {
        /// 打开会话详情侧栏到首帧可见。
        case inspectorOpen = "inspector_open"
        /// 点击/切换会话到聊天内容面首帧可见。
        case sessionOpen = "session_open"
        /// 点击/回车发送消息到乐观气泡（或排队追问条）首帧可见。
        case messageSend = "message_send"
        /// 后台返回前台（预算 ≤ 300 ms）到首帧可见。
        case foregroundResume = "foreground_resume"

        /// 目标首帧预算（毫秒）：常规交互反馈 ≤ 100 ms（M1），后台恢复前台 ≤ 300 ms（G3）。
        public var budgetMs: Double {
            switch self {
            case .inspectorOpen, .sessionOpen, .messageSend:
                return 100
            case .foregroundResume:
                return 300
            }
        }

        /// 最大允许存活时长（秒）：超出后视为已悬挂/取消遗漏的无效区间，结束时直接丢弃样本。
        public var maxAgeSeconds: TimeInterval {
            max(5.0, (budgetMs / 1000.0) * 20.0)
        }
    }

    public static let defaultScope = "default"

    private struct IntervalKey: Hashable {
        let interaction: Interaction
        let scope: String
    }

    private struct PendingInterval {
        let token: UInt64
        let start: CFTimeInterval
        let state: OSSignpostIntervalState
    }

    private static let subsystem = "io.happyclaw.interaction"
    private static let signposter = OSSignposter(subsystem: subsystem, category: .pointsOfInterest)
    private static let logger = Logger(subsystem: subsystem, category: "timing")
    private static var pending: [IntervalKey: PendingInterval] = [:]
    private static var nextToken: UInt64 = 0

    #if DEBUG
    /// Debug-only clock hook for deterministic stale-interval expiry tests without `Task.sleep`.
    static var monotonicNow: () -> CFTimeInterval = { CACurrentMediaTime() }
    #endif

    private static func currentMonotonicTime() -> CFTimeInterval {
        #if DEBUG
        return monotonicNow()
        #else
        return CACurrentMediaTime()
        #endif
    }

    public private(set) static var lastCompletedDurationMs: [Interaction: Double] = [:]
    private static var lastCompletedByKey: [IntervalKey: Double] = [:]

    public static func lastCompletedDurationMs(
        for interaction: Interaction,
        scope: String = defaultScope
    ) -> Double? {
        lastCompletedByKey[IntervalKey(interaction: interaction, scope: scope)]
    }

    public static func isPending(
        _ interaction: Interaction,
        scope: String = defaultScope
    ) -> Bool {
        pending[IntervalKey(interaction: interaction, scope: scope)] != nil
    }

    @discardableResult
    public static func begin(
        _ interaction: Interaction,
        scope: String = defaultScope
    ) -> UInt64 {
        let key = IntervalKey(interaction: interaction, scope: scope)
        if let existing = pending.removeValue(forKey: key) {
            signposter.endInterval("interaction", existing.state, "superseded")
        }
        nextToken &+= 1
        let token = nextToken
        let state = signposter.beginInterval(
            "interaction",
            id: signposter.makeSignpostID(),
            "\(interaction.rawValue, privacy: .public)"
        )
        pending[key] = PendingInterval(token: token, start: currentMonotonicTime(), state: state)
        return token
    }

    /// 在目标视图 `onAppear` 或状态挂载后调用：等到下一次主线程循环（即首帧提交之后）再结束计时。
    /// 捕获当前区间的 `token`，若下一帧提交前已被新一轮同键交互 supersede，不会误结束新区间。
    public static func endAfterFirstFrame(
        _ interaction: Interaction,
        scope: String = defaultScope,
        matchingToken: UInt64? = nil
    ) {
        let key = IntervalKey(interaction: interaction, scope: scope)
        guard let currentToken = pending[key]?.token else { return }
        if let matchingToken, currentToken != matchingToken {
            return
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                _ = end(interaction, scope: scope, matchingToken: currentToken)
            }
        }
    }

    @discardableResult
    public static func end(
        _ interaction: Interaction,
        scope: String = defaultScope,
        matchingToken: UInt64? = nil
    ) -> Double? {
        let key = IntervalKey(interaction: interaction, scope: scope)
        if let matchingToken, pending[key]?.token != matchingToken {
            return nil
        }
        guard let entry = pending.removeValue(forKey: key) else { return nil }
        let elapsedSeconds = max(0, currentMonotonicTime() - entry.start)
        if elapsedSeconds > interaction.maxAgeSeconds {
            signposter.endInterval("interaction", entry.state, "expired")
            return nil
        }
        signposter.endInterval("interaction", entry.state)
        let elapsedMs = elapsedSeconds * 1000
        lastCompletedDurationMs[interaction] = elapsedMs
        lastCompletedByKey[key] = elapsedMs
        logger.notice("\(interaction.rawValue, privacy: .public) ms=\(elapsedMs, format: .fixed(precision: 1), privacy: .public)")
        return elapsedMs
    }

    public static func cancel(
        _ interaction: Interaction,
        scope: String = defaultScope,
        matchingToken: UInt64? = nil
    ) {
        let key = IntervalKey(interaction: interaction, scope: scope)
        if let matchingToken, pending[key]?.token != matchingToken {
            return
        }
        guard let entry = pending.removeValue(forKey: key) else { return }
        signposter.endInterval("interaction", entry.state, "cancelled")
    }

    public static func cancelAll(inScope scope: String) {
        let matchingKeys = pending.keys.filter { $0.scope == scope }
        for key in matchingKeys {
            if let entry = pending.removeValue(forKey: key) {
                signposter.endInterval("interaction", entry.state, "cancelled")
            }
        }
    }

    #if DEBUG
    static func resetForTesting() {
        for key in Array(pending.keys) {
            if let entry = pending.removeValue(forKey: key) {
                signposter.endInterval("interaction", entry.state, "cancelled")
            }
        }
        lastCompletedDurationMs.removeAll()
        lastCompletedByKey.removeAll()
        nextToken = 0
        monotonicNow = { CACurrentMediaTime() }
    }
    #endif
}

/// Pure, deterministic state-machine policies governing when UI surfaces begin, end, or cancel
/// `HCInteractionTiming` intervals (#141). Kept free of SwiftUI `View` state so every transition
/// path can be unit-tested directly.
public enum HCInteractionTimingPolicy {
    public enum ForegroundResumeAction: Equatable, Sendable {
        case none
        case begin
        case beginAndEndAfterFirstFrame
        case endAfterFirstFrame
        case cancel
    }

    /// Evaluates a scene phase change for `.foregroundResume` timing.
    /// - Handles `background -> inactive -> active`, direct `background -> active` (skipping `.inactive`),
    ///   initial foreground launch (`wasInBackground == false`), and aborting back to `.background` mid-resume.
    public static func evaluateForegroundPhaseChange(
        newPhase: HCScenePhase,
        wasInBackground: inout Bool,
        isPending: Bool
    ) -> ForegroundResumeAction {
        switch newPhase {
        case .background:
            wasInBackground = true
            return isPending ? .cancel : .none
        case .inactive:
            if wasInBackground, !isPending {
                return .begin
            }
            return .none
        case .active:
            guard wasInBackground else { return .none }
            wasInBackground = false
            return isPending ? .endAfterFirstFrame : .beginAndEndAfterFirstFrame
        }
    }

    /// Decides whether clicking/tapping a session entry should begin `.sessionOpen`.
    public static func shouldBeginSessionOpen(
        currentWorkspaceJid: String?,
        currentSessionId: String?,
        targetWorkspaceJid: String,
        targetSessionId: String,
        pushesCompactNavigationDetail: Bool = false
    ) -> Bool {
        if pushesCompactNavigationDetail {
            return true
        }
        return currentWorkspaceJid != targetWorkspaceJid || currentSessionId != targetSessionId
    }

    /// Verifies that an async `selectSession` transition actually landed on the target session;
    /// if cancelled, closed, or redirected before mounting, the caller cancels `.sessionOpen`.
    public static func didEstablishTargetSession(
        isTaskCancelled: Bool,
        isAccountClosed: Bool,
        currentWorkspaceJid: String?,
        currentSessionId: String?,
        targetWorkspaceJid: String,
        targetSessionId: String
    ) -> Bool {
        guard !isTaskCancelled, !isAccountClosed else { return false }
        return currentWorkspaceJid == targetWorkspaceJid && currentSessionId == targetSessionId
    }

    /// Decides whether a timeline tail change represents a newly visible user-sent message bubble.
    /// Note: in `ChatMessage`, `isFromMe == true` denotes assistant/bot messages while `false` denotes the user.
    public static func shouldEndMessageSendOnTailChange(
        oldTailId: String?,
        newTailId: String?,
        newTailIsFromAssistant: Bool?
    ) -> Bool {
        guard let newTailId, newTailId != oldTailId else { return false }
        return newTailIsFromAssistant == false
    }

    /// Decides whether a change in queued follow-up count represents a newly visible queued follow-up pill.
    public static func shouldEndMessageSendOnFollowUpCountChange(
        oldCount: Int,
        newCount: Int
    ) -> Bool {
        newCount > oldCount
    }

    /// Decides whether `triggerSendDraft` must cancel `.messageSend` once `sendCurrentDraft` returns.
    /// Cancels both when `didSend == false` AND when `didSend == true` via an outbox retry/dedup path
    /// that appended neither a new user optimistic tail message nor a new queued follow-up row.
    public static func shouldCancelMessageSendAfterCompletion(
        didSend: Bool,
        priorTailId: String?,
        currentTailId: String?,
        currentTailIsFromAssistant: Bool? = false,
        priorFollowUpCount: Int,
        currentFollowUpCount: Int
    ) -> Bool {
        guard didSend else { return true }
        let insertedNewUserTail = currentTailId != nil
            && currentTailId != priorTailId
            && currentTailIsFromAssistant == false
        let insertedNewFollowUp = currentFollowUpCount > priorFollowUpCount
        return !insertedNewUserTail && !insertedNewFollowUp
    }
}

@MainActor
extension SceneSession {
    /// User-initiated session switch entry point: begins a scene-scoped `.sessionOpen` signpost
    /// when transitioning to a new session, spawns `selectSession`, and cancels `.sessionOpen`
    /// if the switch is cancelled, closed, or superseded before landing on the target session.
    @discardableResult
    public func openSessionFromUserAction(
        workspaceJid: String,
        sessionId: String,
        switchToChat: Bool = false
    ) -> Task<Void, Never> {
        let scope = timingScope
        let didBeginTiming = HCInteractionTimingPolicy.shouldBeginSessionOpen(
            currentWorkspaceJid: selectedWorkspaceJid,
            currentSessionId: selectedSessionId,
            targetWorkspaceJid: workspaceJid,
            targetSessionId: sessionId
        )
        let timingToken: UInt64? = didBeginTiming
            ? HCInteractionTiming.begin(.sessionOpen, scope: scope)
            : nil
        return Task {
            await selectSession(workspaceJid: workspaceJid, sessionId: sessionId, switchToChat: switchToChat)
            if let timingToken, !HCInteractionTimingPolicy.didEstablishTargetSession(
                isTaskCancelled: Task.isCancelled,
                isAccountClosed: accountSession?.isClosed ?? false,
                currentWorkspaceJid: selectedWorkspaceJid,
                currentSessionId: selectedSessionId,
                targetWorkspaceJid: workspaceJid,
                targetSessionId: sessionId
            ) {
                HCInteractionTiming.cancel(.sessionOpen, scope: scope, matchingToken: timingToken)
            }
        }
    }
}
