import Foundation

/// Two-state restart recovery classification for persisted outbox entries:
/// - Entries that crashed before any HTTP dispatch left the device are safely `.retryable`.
/// - Entries that were already dispatched (or mid chunk-finish) when the app terminated without confirmation
///   are marked `.unconfirmed` to prevent blind duplicate resends.
public enum HCOutboxRecoveryState: String, Equatable, Sendable, Codable {
    case retryable
    case unconfirmed
    case manualOnly
}

public struct HCOutboxRecoveryDecision: Equatable, Sendable {
    public let state: HCOutboxRecoveryState
    public let canAutoRetry: Bool
    public let restoredError: String?

    public init(state: HCOutboxRecoveryState, canAutoRetry: Bool, restoredError: String?) {
        self.state = state
        self.canAutoRetry = canAutoRetry
        self.restoredError = restoredError
    }
}

public enum HCOutboxRecoveryPolicy {
    public static func evaluate(
        wasSending: Bool,
        hasDispatched: Bool,
        chunkFinishInFlight: Bool,
        previousCanAutoRetry: Bool,
        previousError: String?,
        withinDedupWindow: Bool
    ) -> HCOutboxRecoveryDecision {
        if !withinDedupWindow {
            return HCOutboxRecoveryDecision(
                state: .manualOnly,
                canAutoRetry: false,
                restoredError: "已超过 24 小时自动重发窗口，请确认历史记录后手动重试或删除。"
            )
        }
        if chunkFinishInFlight {
            return HCOutboxRecoveryDecision(
                state: .unconfirmed,
                canAutoRetry: false,
                restoredError: "上次附件上传完成时应用中断，请确认历史记录后手动重试或删除。"
            )
        }
        if wasSending && hasDispatched {
            return HCOutboxRecoveryDecision(
                state: .unconfirmed,
                canAutoRetry: false,
                restoredError: "上次消息已发出但未收到服务端确认，请确认历史记录后手动重试或删除（避免重复发送）。"
            )
        }
        if wasSending && previousCanAutoRetry {
            return HCOutboxRecoveryDecision(
                state: .retryable,
                canAutoRetry: true,
                restoredError: "上次发送在发出前中断，正在自动重试（已保留原消息编号避免重复）。"
            )
        }
        return HCOutboxRecoveryDecision(
            state: previousCanAutoRetry ? .retryable : .manualOnly,
            canAutoRetry: previousCanAutoRetry,
            restoredError: previousError
        )
    }
}
