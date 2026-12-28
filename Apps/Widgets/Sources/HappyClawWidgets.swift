import SwiftUI
import WidgetKit

/// Single WidgetKit extension entry point mounting all 6 HappyClaw native components (RFC-0002 §4.2):
/// - 2 Home / Lock Screen Widgets (`HappyClawStatus`, `HappyClawActivity`)
/// - 1 Push-driven Fleet Live Activity (`HappyClawFleetLiveActivity`)
/// - 3 Control Center / Lock Screen / Action Button `ControlWidget`s
@main
struct HappyClawWidgetBundle: WidgetBundle {
    var body: some Widget {
        HappyClawStatusWidget()
        HappyClawActivityWidget()
        HappyClawFleetLiveActivity()
        HCNewChatControl()
        HCVoiceAskControl()
        HCPendingInboxControl()
    }
}
