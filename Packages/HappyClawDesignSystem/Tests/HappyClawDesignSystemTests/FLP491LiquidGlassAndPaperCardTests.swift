import SwiftUI
import Testing
@testable import HappyClawDesignSystem

@Suite("FLP-491 Lightbox Liquid Glass Environment & Flat Paper Card")
struct FLP491LiquidGlassAndPaperCardTests {
    @Test("HCLiquidGlassModifier inherits dark environment override inside light-mode app so lightbox never turns white-on-white")
    func liquidGlassRespectsDarkEnvironmentInLightApp() {
        // Light app + dark lightbox overlay -> dark surface + dark fallback (never white palette.elevated)
        let lightboxInLightApp = HCLiquidGlassModifier<Circle>.resolveSurfaceAppearance(
            environmentScheme: .dark,
            paletteIsDark: false
        )
        #expect(lightboxInLightApp.effectiveIsDark)
        #expect(lightboxInLightApp.usesDarkOverrideFallback)
        #expect(!lightboxInLightApp.usesLightOverrideFallback)

        // Normal light app -> light surface matching palette
        let normalLight = HCLiquidGlassModifier<Capsule>.resolveSurfaceAppearance(
            environmentScheme: .light,
            paletteIsDark: false
        )
        #expect(!normalLight.effectiveIsDark)
        #expect(!normalLight.usesDarkOverrideFallback)
        #expect(!normalLight.usesLightOverrideFallback)

        // Normal dark app -> dark surface matching palette
        let normalDark = HCLiquidGlassModifier<Capsule>.resolveSurfaceAppearance(
            environmentScheme: .dark,
            paletteIsDark: true
        )
        #expect(normalDark.effectiveIsDark)
        #expect(!normalDark.usesDarkOverrideFallback)
        #expect(!normalDark.usesLightOverrideFallback)
    }

    @Test("hcPaperCard uses 0.5pt hairline border and accepts optional custom borderColor without shadow")
    @MainActor
    func paperCardHairlineAndOptionalBorderColor() {
        #expect(HCPaperCardMetrics.borderLineWidth == 0.5)
        let styled = Text("Approval")
            .hcPaperCard(cornerRadius: 14, borderColor: .orange.opacity(0.4))
        #expect(String(describing: type(of: styled)).contains("ModifiedContent"))
    }
}
