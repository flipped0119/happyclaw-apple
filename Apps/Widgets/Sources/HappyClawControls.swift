import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Control Center / Lock Screen / Action Button Controls (RFC-0002 §4.2)

/// Control Center / Lock Screen / Action Button: open a fresh HappyClaw chat draft.
@available(iOS 18.0, *)
struct HCNewChatControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "io.happyclaw.control.new-chat") {
            ControlWidgetButton(action: HCOpenNewChatIntent()) {
                Label("新对话", systemImage: "square.and.pencil")
            }
        }
        .displayName("发起新对话")
        .description("打开 HappyClaw 并准备一条新对话草稿。")
    }
}

/// Control Center / Lock Screen / Action Button: jump straight into HappyClaw voice ask.
@available(iOS 18.0, *)
struct HCVoiceAskControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "io.happyclaw.control.voice-ask") {
            ControlWidgetButton(action: HCOpenVoiceAskIntent()) {
                Label("语音提问", systemImage: "mic.fill")
            }
        }
        .displayName("语音提问")
        .description("打开 HappyClaw 并立即进入语音提问。")
    }
}

/// Control Center / Lock Screen / Action Button: open the pending approvals & questions inbox.
@available(iOS 18.0, *)
struct HCPendingInboxControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "io.happyclaw.control.pending-inbox") {
            ControlWidgetButton(action: HCOpenPendingInboxIntent()) {
                Label("待处理", systemImage: "tray.full.fill")
            }
        }
        .displayName("待处理事项")
        .description("打开 HappyClaw 待确认与待回答收件箱。")
    }
}
