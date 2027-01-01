import Testing
@testable import HappyClawDesignSystem

@Suite("HCNativeButtonPolicy")
struct HCNativeButtonStylesTests {
    @Test func glassResolvesToNativeLiquidGlassWhenSupportedAndNotReduced() {
        #expect(
            HCNativeButtonPolicy.resolveGlass(
                prominent: false,
                reduceTransparency: false,
                reduceGlassEffects: false,
                supportsLiquidGlass: true
            ) == .nativeGlass
        )
        #expect(
            HCNativeButtonPolicy.resolveGlass(
                prominent: true,
                reduceTransparency: false,
                reduceGlassEffects: false,
                supportsLiquidGlass: true
            ) == .nativeGlassProminent
        )
    }

    @Test func glassFallsBackToBorderedUnderReduceTransparencyOrReducedGlassOrLegacyOS() {
        #expect(
            HCNativeButtonPolicy.resolveGlass(
                prominent: false,
                reduceTransparency: true,
                reduceGlassEffects: false,
                supportsLiquidGlass: true
            ) == .fallbackBordered
        )
        #expect(
            HCNativeButtonPolicy.resolveGlass(
                prominent: true,
                reduceTransparency: true,
                reduceGlassEffects: false,
                supportsLiquidGlass: true
            ) == .fallbackBorderedProminent
        )
        #expect(
            HCNativeButtonPolicy.resolveGlass(
                prominent: false,
                reduceTransparency: false,
                reduceGlassEffects: true,
                supportsLiquidGlass: true
            ) == .fallbackBordered
        )
        #expect(
            HCNativeButtonPolicy.resolveGlass(
                prominent: true,
                reduceTransparency: false,
                reduceGlassEffects: false,
                supportsLiquidGlass: false
            ) == .fallbackBorderedProminent
        )
    }

    @Test func chipResolvesToBorderedProminentWhenSelectedAndBorderedOtherwise() {
        #expect(HCNativeButtonPolicy.resolveChip(selected: true) == .borderedProminent)
        #expect(HCNativeButtonPolicy.resolveChip(selected: false) == .bordered)
    }
}
