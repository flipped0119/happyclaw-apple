import Testing
@testable import HappyClawDesignTokens

@Suite("Mac neutral surfaces")
struct NeutralSurfacesTests {
    @Test("neutralGray keeps luma and alpha and has no tint")
    func neutralGrayKeepsLuma() {
        let warm = RGBColorToken(hex: "#1A1917", alpha: 0.5)
        let gray = warm.neutralGray
        #expect(gray.red == gray.green && gray.green == gray.blue)
        #expect(abs(gray.relativeLuminance - warm.relativeLuminance) < 0.002)
        #expect(gray.alpha == 0.5)
        #expect(RGBColorToken(hex: "#FFFFFF").neutralGray.hex == "#FFFFFF")
        #expect(RGBColorToken(hex: "#000000").neutralGray.hex == "#000000")
    }

    @Test("Every theme keeps its accent and status colours and text contrast after neutralising")
    func themesKeepAccentAndContrast() {
        for palette in HappyClawTokenPalette.allCases {
            for isDark in [false, true] {
                let base = HappyClawColorTokens.resolve(palette: palette, isDark: isDark)
                let mac = base.neutralizingSurfaces()
                #expect(mac.accent == base.accent)
                #expect(mac.accentSoft == base.accentSoft)
                #expect(mac.danger == base.danger && mac.success == base.success && mac.warning == base.warning)
                #expect(mac.isDark == base.isDark)
                #expect(mac.canvas.red == mac.canvas.green && mac.canvas.green == mac.canvas.blue)
                #expect(mac.textPrimary.contrastRatio(with: mac.canvas) >= 4.5, "\(palette) dark=\(isDark)")
                // Secondary text keeps the contrast it had (±0.3) on the neutral canvas.
                #expect(
                    mac.textSecondary.contrastRatio(with: mac.canvas) >= base.textSecondary.contrastRatio(with: base.canvas) - 0.3,
                    "\(palette) dark=\(isDark)"
                )
            }
        }
    }
}
