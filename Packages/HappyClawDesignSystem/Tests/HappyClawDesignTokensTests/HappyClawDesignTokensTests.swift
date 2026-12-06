import Testing
import HappyClawCore
@testable import HappyClawDesignTokens

@Suite("HappyClawDesignTokens")
struct HappyClawDesignTokensTests {
    @Test("All color schemes and modes meet WCAG AAA/AA text readability contrast")
    func allSchemesAndModesMeetWCAGTextContrast() {
        for scheme in HappyClawColorScheme.allCases {
            for isDark in [false, true] {
                let tokens = HappyClawColorTokens.resolve(scheme: scheme, isDark: isDark)
                let primaryRatio = tokens.textPrimary.contrastRatio(with: tokens.canvas)
                #expect(primaryRatio >= 7.0)
                let secondaryRatio = tokens.textSecondary.contrastRatio(with: tokens.elevated)
                #expect(secondaryRatio >= 4.5)
                #expect(tokens.textMuted.contrastRatio(with: tokens.surface) >= 4.5)
                #expect(tokens.onAccent.contrastRatio(with: tokens.accent) >= 4.5)
            }
        }
    }

    @Test("Orange light palette matches official HappyClaw Claude terracotta tokens")
    func orangeLightMatchesOfficialClaudePaperTokens() {
        let tokens = HappyClawColorTokens.resolve(scheme: .orange, isDark: false)
        #expect(tokens.canvas.hex == "#FAF9F5")
        #expect(tokens.accent.hex == "#C96442")
    }

    @Test("Neutral dark palette uses true OLED black canvas with elevated charcoal surface")
    func neutralDarkUsesTrueOLEDBlackCanvas() {
        let tokens = HappyClawColorTokens.resolve(scheme: .neutral, isDark: true)
        #expect(tokens.canvas.hex == "#000000")
        #expect(tokens.surface.hex == "#111114")
        #expect(tokens.isDark == true)
    }
}
