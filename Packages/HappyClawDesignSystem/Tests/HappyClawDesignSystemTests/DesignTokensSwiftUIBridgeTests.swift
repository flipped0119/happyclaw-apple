import SwiftUI
import Testing
import HappyClawCore
import HappyClawDesignTokens
@testable import HappyClawDesignSystem

@Suite("Design token SwiftUI bridge")
struct DesignTokensSwiftUIBridgeTests {
    @Test("Every text style maps to the SwiftUI style of the same name")
    func textStyles() {
        let expected: [HappyClawTextStyle: Font.TextStyle] = [
            .title3: .title3, .headline: .headline, .body: .body, .subheadline: .subheadline,
            .footnote: .footnote, .caption: .caption, .caption2: .caption2,
        ]
        for style in HappyClawTextStyle.allCases {
            #expect(style.swiftUI == expected[style])
        }
    }

    @Test("Role fonts are Dynamic Type text-style fonts")
    func roleFonts() {
        for role in HappyClawTypeRole.allCases {
            #if os(macOS)
            let size = CGFloat(role.textStyle.basePointSize)
            #expect(Font.hc(role) == Font.system(size: size, weight: role.defaultWeight.swiftUI, design: .default))
            #expect(Font.hc(role, weight: .bold) == Font.system(size: size, weight: .bold, design: .default))
            #else
            #expect(Font.hc(role) == Font.system(role.textStyle.swiftUI, design: .default, weight: role.defaultWeight.swiftUI))
            #expect(Font.hc(role, weight: .bold) == Font.system(role.textStyle.swiftUI, design: .default, weight: .bold))
            #endif
        }
    }

    @Test("Weights, spacing and radii convert without loss")
    func scalars() {
        #expect(HappyClawFontWeight.semibold.swiftUI == .semibold)
        #expect(HappyClawFontWeight.allCases.count == 4)
        #expect(HappyClawSpacing.lg.value == 16)
        #expect(HappyClawRadius.md.value == 10)
        #expect(HappyClawRadius.xl.shape.cornerSize == CGSize(width: 20, height: 20))
        #expect(HappyClawRadius.xl.shape.style == .continuous)
    }

    @Test("Glass roles: nav is interactive, sheet is not")
    func glassRoles() {
        #expect(HCGlassRole.nav.isInteractive)
        #expect(!HCGlassRole.sheet.isInteractive)
    }

    @Test("Palette accessors resolve the semantic tokens of the active theme")
    func paletteAccessors() {
        for scheme in HappyClawColorScheme.allCases {
            for isDark in [false, true] {
                let palette = HappyClawPalette(scheme: scheme, isDark: isDark, useAnthropicSerif: false)
                #expect(palette.status(.running) == Color(token: palette.tokens.status(.running)))
                #expect(palette.statusSoft(.failed) == Color(token: palette.tokens.statusSoft(.failed)))
                #expect(palette.layer(.raised) == palette.groupedCard)
                #expect(palette.tagForeground == Color(token: palette.tokens.tagForeground))
                #expect(palette.workspaceColor(for: "x") == Color(token: HappyClawWorkspaceColor.color(for: "x", isDark: isDark)))
            }
        }
    }
}
