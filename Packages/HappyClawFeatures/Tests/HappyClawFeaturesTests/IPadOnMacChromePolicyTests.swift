import Testing
import CoreGraphics
import HappyClawCore
@testable import HappyClawFeatures

@Suite("iPad build on a Mac: chrome and sidebar density")
struct IPadOnMacChromePolicyTests {
    @Test func activeOnlyOnMacOrWithLaunchArgument() {
        #expect(HCiPadOnMacChromePolicy.resolve(isiOSAppOnMac: true, arguments: []))
        #expect(HCiPadOnMacChromePolicy.resolve(isiOSAppOnMac: false, arguments: ["app", "--hc-ipad-on-mac"]))
        #expect(!HCiPadOnMacChromePolicy.resolve(isiOSAppOnMac: false, arguments: ["app", "--open-chat"]))
    }

    @Test func macCardListKeepsASlimmerGutter() {
        #expect(HCiPadOnMacChromePolicy.cardListSideMargin(isActive: true, listWidth: 340) == 10)
        #expect(HCiPadOnMacChromePolicy.cardListSideMargin(isActive: false, listWidth: 340)
            == SessionCardMetrics.sideMargin(forListWidth: 340))
    }

    @Test func macRowsShowStatusOnceInTheTimeSlot() {
        #expect(HCiPadOnMacChromePolicy.rowStyle(isActive: true).statusReplacesTime)
        #expect(!HCiPadOnMacChromePolicy.rowStyle(isActive: false).statusReplacesTime)
        #expect(HCiPadOnMacChromePolicy.rowStyle(isActive: false).verticalInset == 12)
    }
}
