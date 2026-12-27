import SwiftUI
import HappyClawDesignSystem

// Keep this in the module that uses it. As public API of another package it can fail to link in Release
// (seen with Xcode 27.2, macOS `swift test -c release`): the caller then references the opaque type of
// `ToolbarContentBuilder.buildLimitedAvailability` (from `if #available`), which SwiftUI does not export.
extension ToolbarContent {
    /// Mac: no shared glass capsule behind the items (plain glyphs, as in Mail and NetNewsWire).
    @ToolbarContentBuilder
    func hcPlainToolbarGlyphsOnMac() -> some ToolbarContent {
        if #available(iOS 26, macOS 26, *), HCPlatform.isMac {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}
