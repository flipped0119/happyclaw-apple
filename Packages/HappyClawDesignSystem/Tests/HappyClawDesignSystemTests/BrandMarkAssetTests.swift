import HappyClawCore
import Testing
@testable import HappyClawDesignSystem

@Suite("HCBrandMark bundled PNG assets")
struct BrandMarkAssetTests {
    @Test("Every HCAssistantIconStyle resolves a non-nil bundled PNG without silent fallback")
    func allAssistantIconStylesHaveBundledAssets() {
        for style in HCAssistantIconStyle.allCases {
            #expect(
                HCBrandMark.hasBundledAsset(for: style),
                "Missing bundled PNG resource '\(HCBrandMark.resourceName(for: style))' for \(style.rawValue)"
            )
        }
    }
}
