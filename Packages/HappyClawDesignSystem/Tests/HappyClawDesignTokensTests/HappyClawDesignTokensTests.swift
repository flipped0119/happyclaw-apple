import Testing
@testable import HappyClawDesignTokens

@Suite("HappyClawDesignTokens")
struct HappyClawDesignTokensTests {
    @Test("All token palettes and modes meet WCAG AAA/AA text readability contrast without HappyClawCore")
    func allPalettesAndModesMeetWCAGTextContrast() {
        #expect(HappyClawTokenPalette.allCases.count == 9)
        for palette in HappyClawTokenPalette.allCases {
            #expect(palette.id == palette.rawValue)
            for isDark in [false, true] {
                let tokens = HappyClawColorTokens.resolve(palette: palette, isDark: isDark)
                #expect(tokens.isDark == isDark)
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
        let tokens = HappyClawColorTokens.resolve(palette: .orange, isDark: false)
        #expect(tokens.canvas.hex == "#FAF9F5")
        #expect(tokens.accent.hex == "#C96442")
    }

    @Test("Neutral dark palette uses true OLED black canvas with elevated charcoal surface")
    func neutralDarkUsesTrueOLEDBlackCanvas() {
        let tokens = HappyClawColorTokens.resolve(palette: .neutral, isDark: true)
        #expect(tokens.canvas.hex == "#000000")
        #expect(tokens.surface.hex == "#111114")
        #expect(tokens.isDark == true)
    }

    @Test("resolve(schemeID:isDark:) resolves known identifiers and falls back to orange for unknown values")
    func resolveBySchemeIDFallsBackToOrange() {
        #expect(
            HappyClawColorTokens.resolve(schemeID: "teal", isDark: false)
                == HappyClawColorTokens.resolve(palette: .teal, isDark: false)
        )
        #expect(
            HappyClawColorTokens.resolve(schemeID: "midnight", isDark: true)
                == HappyClawColorTokens.resolve(palette: .midnight, isDark: true)
        )
        #expect(
            HappyClawColorTokens.resolve(schemeID: "removed-legacy-theme", isDark: false)
                == HappyClawColorTokens.resolve(palette: .orange, isDark: false)
        )
        #expect(
            HappyClawColorTokens.resolve(schemeID: "", isDark: true)
                == HappyClawColorTokens.resolve(palette: .orange, isDark: true)
        )
    }
}
