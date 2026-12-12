import SwiftUI
import Testing
import HappyClawDesignTokens
@testable import HappyClawDesignSystem

@Suite("Dynamic Type prose font")
struct DynamicTypeProseFontTests {
    @Test("Standard prose sizes map to the text style with the same default point size")
    func proseSizesMapToTextStyles() {
        #expect(HappyClawPalette.proseTextStyle(forSize: 17) == .body)
        #expect(HappyClawPalette.proseTextStyle(forSize: 16) == .callout)
        #expect(HappyClawPalette.proseTextStyle(forSize: 15) == .subheadline)
        #expect(HappyClawPalette.proseTextStyle(forSize: 13) == .footnote)
        #expect(HappyClawPalette.proseTextStyle(forSize: 14) == nil)
    }

    @Test("Type roles used for former fixed sizes keep the default point size of common cases")
    func roleBaseSizes() {
        #expect(HappyClawTypeRole.caption.textStyle.basePointSize == 12)
        #expect(HappyClawTypeRole.section.textStyle.basePointSize == 13)
        #expect(HappyClawTypeRole.meta.textStyle.basePointSize == 15)
        #expect(HappyClawTypeRole.micro.textStyle.basePointSize == 11)
    }
}
