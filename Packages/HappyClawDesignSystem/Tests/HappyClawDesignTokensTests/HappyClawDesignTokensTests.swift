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

    @Test("Dark themes use layered graphite surfaces and limit text glare", arguments: HappyClawTokenPalette.allCases)
    func darkPaletteContrast(_ palette: HappyClawTokenPalette) {
        let tokens = HappyClawColorTokens.resolve(palette: palette, isDark: true)
        #expect(tokens.canvas.hex != "#000000")
        #expect(tokens.canvas.relativeLuminance >= 0.006)
        #expect(tokens.canvas.relativeLuminance < tokens.surface.relativeLuminance)
        #expect(tokens.surface.relativeLuminance < tokens.elevated.relativeLuminance)
        #expect(tokens.codeBackground.relativeLuminance >= 0.006)
        #expect(tokens.codeBackground.contrastRatio(with: tokens.canvas) <= 1.1)

        let primaryRatio = tokens.textPrimary.contrastRatio(with: tokens.canvas)
        #expect((9.0...15.0).contains(primaryRatio))
        #expect(tokens.textPrimary.contrastRatio(with: tokens.surface) >= 7.0)
        #expect(tokens.textMuted.contrastRatio(with: tokens.elevated) >= 4.5)
    }

    @Test("Dark status colors stay subdued and readable on cards", arguments: HappyClawTokenPalette.allCases)
    func darkStatusColors(_ palette: HappyClawTokenPalette) {
        let tokens = HappyClawColorTokens.resolve(palette: palette, isDark: true)
        for color in [tokens.success, tokens.warning, tokens.danger] {
            #expect(color.contrastRatio(with: tokens.surface) >= 4.5, "\(color.hex)")
            #expect(color.contrastRatio(with: tokens.elevated) >= 4.5, "\(color.hex)")
            let spread = max(color.red, color.green, color.blue) - min(color.red, color.green, color.blue)
            #expect(spread <= 0.4, "\(color.hex)")
        }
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
