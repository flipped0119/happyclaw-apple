import SwiftUI
import Testing
@testable import HappyClawChatUI

@Suite("ChatToolbarAvailabilityRegression")
struct ChatToolbarAvailabilityRegressionTests {
    @MainActor
    @Test("hcToolbar builds plain-Mac and default toolbar modifiers without ToolbarContentBuilder availability symbols")
    func buildsToolbarModifiers() {
        let plain = Text("chat").hcToolbar(plainGlyphsOnMac: true) {
            ToolbarItem(placement: .primaryAction) {
                Text("action")
            }
        }
        let standard = Text("chat").hcToolbar(plainGlyphsOnMac: false) {
            ToolbarItem(placement: .primaryAction) {
                Text("action")
            }
        }
        #expect(String(describing: type(of: plain)).isEmpty == false)
        #expect(String(describing: type(of: standard)).isEmpty == false)
    }
}
