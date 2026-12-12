import Testing
import HappyClawCore
import HappyClawDesignTokens
@testable import HappyClawDesignSystem

@Suite("HappyClawDesignSystem Token Bridge")
struct DesignTokensBridgeTests {
    @Test("HappyClawColorScheme and HappyClawTokenPalette stay in exact 1:1 rawValue bijection")
    func colorSchemeAndTokenPaletteBijection() {
        let coreRawValues = Set(HappyClawColorScheme.allCases.map(\.rawValue))
        let tokenRawValues = Set(HappyClawTokenPalette.allCases.map(\.rawValue))
        #expect(coreRawValues == tokenRawValues)

        for scheme in HappyClawColorScheme.allCases {
            let expectedPalette = HappyClawTokenPalette(rawValue: scheme.rawValue)
            #expect(expectedPalette != nil)
            if let expectedPalette {
                for isDark in [false, true] {
                    #expect(
                        HappyClawColorTokens.resolve(scheme: scheme, isDark: isDark)
                            == HappyClawColorTokens.resolve(palette: expectedPalette, isDark: isDark)
                    )
                    let palette = HappyClawPalette(
                        scheme: scheme,
                        isDark: isDark,
                        useAnthropicSerif: false
                    )
                    let resolved = HappyClawColorTokens.resolve(palette: expectedPalette, isDark: isDark)
                    // The Mac draws the theme on neutral greys (`neutralizingSurfaces`).
                    #expect(palette.tokens == (HCPlatform.isMac ? resolved.neutralizingSurfaces() : resolved))
                }
            }
        }
    }
}
