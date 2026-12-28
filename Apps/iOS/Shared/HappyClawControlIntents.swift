import AppIntents
import Foundation
import HappyClawCore
import HappyClawKit

/// Shared ControlWidget foreground intent that opens a fresh HappyClaw chat draft.
/// Compiled into both `HappyClaw` and `HappyClawWidgets` (RFC-0002 §3.1 / §4.2).
public struct HCOpenNewChatIntent: AppIntent {
    public static let title: LocalizedStringResource = "发起新对话"
    public static let description = IntentDescription("打开 HappyClaw 并准备一条新对话草稿。")
    public static var supportedModes: IntentModes { .foreground(.immediate) }

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        try await HCControlIntentBridge.dispatch(
            route: .ask(prompt: "", workspace: nil, newSession: true),
            trigger: .trustedAppIntent()
        )
        return .result()
    }
}

/// Shared ControlWidget foreground intent that opens HappyClaw voice ask with a short-lived
/// `.trustedAppIntent` trigger (external URLs never auto-activate the microphone).
public struct HCOpenVoiceAskIntent: AppIntent {
    public static let title: LocalizedStringResource = "语音提问"
    public static let description = IntentDescription("打开 HappyClaw 并立即进入语音提问。")
    public static var supportedModes: IntentModes { .foreground(.immediate) }

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        try await HCControlIntentBridge.dispatch(
            route: .voiceAsk(workspace: nil),
            trigger: .trustedAppIntent()
        )
        return .result()
    }
}

/// Shared ControlWidget foreground intent that opens the HappyClaw pending approvals/questions inbox.
public struct HCOpenPendingInboxIntent: AppIntent {
    public static let title: LocalizedStringResource = "待处理事项"
    public static let description = IntentDescription("打开 HappyClaw 待确认与待回答收件箱。")
    public static var supportedModes: IntentModes { .foreground(.immediate) }

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        try await HCControlIntentBridge.dispatch(
            route: .pending,
            trigger: .trustedAppIntent()
        )
        return .result()
    }
}
