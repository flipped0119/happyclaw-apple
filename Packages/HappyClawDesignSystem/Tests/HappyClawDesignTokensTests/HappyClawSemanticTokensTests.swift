import Testing
@testable import HappyClawDesignTokens

@Suite("HappyClaw semantic tokens")
struct HappyClawSemanticTokensTests {
    private static let modes: [(HappyClawTokenPalette, Bool)] = HappyClawTokenPalette.allCases.flatMap { palette in
        [false, true].map { (palette, $0) }
    }

    /// Existing theme colors that miss the status contrast floor. They are kept as-is so this
    /// change does not alter any visuals; the theme consolidation removes or fixes them. The list
    /// must stay exact: fixing a color without removing it here fails the test.
    private static let knownLowContrastStatus: Set<String> = [
        "neutral-light-waiting",
        "neutral-light-done",
        "teal-light-waiting",
    ]

    private static func key(_ palette: HappyClawTokenPalette, _ isDark: Bool, _ status: HappyClawRunStatus) -> String {
        "\(palette.rawValue)-\(isDark ? "dark" : "light")-\(status.rawValue)"
    }

    @Test("Status colors stay distinguishable on base and raised layers and on their soft background")
    func statusContrast() {
        var lowContrast: Set<String> = []
        for (palette, isDark) in Self.modes {
            let tokens = HappyClawColorTokens.resolve(palette: palette, isDark: isDark)
            for status in HappyClawRunStatus.allCases {
                let color = tokens.status(status)
                let soft = tokens.statusSoft(status).composited(over: tokens.layer(.raised))
                let ratios = [
                    color.contrastRatio(with: tokens.layer(.base)),
                    color.contrastRatio(with: tokens.layer(.raised)),
                    color.contrastRatio(with: soft),
                ]
                // WCAG 1.4.11 non-text contrast for indicators and bold status labels.
                if ratios.contains(where: { $0 < 3.0 }) {
                    lowContrast.insert(Self.key(palette, isDark, status))
                }
                // Even known exceptions must stay recognizable.
                #expect(ratios.allSatisfy { $0 >= 2.5 }, "\(Self.key(palette, isDark, status)): \(ratios)")
            }
        }
        #expect(lowContrast == Self.knownLowContrastStatus)
    }

    @Test("Status soft backgrounds are translucent versions of the status color")
    func statusSoftDerivesFromStatus() {
        for (palette, isDark) in Self.modes {
            let tokens = HappyClawColorTokens.resolve(palette: palette, isDark: isDark)
            for status in HappyClawRunStatus.allCases {
                let soft = tokens.statusSoft(status)
                #expect(soft.hex == tokens.status(status).hex)
                #expect(soft.alpha > 0 && soft.alpha < 0.3)
            }
            #expect(tokens.status(.running) == tokens.accent)
            #expect(tokens.status(.waiting) == tokens.warning)
            #expect(tokens.status(.failed) == tokens.danger)
            #expect(tokens.status(.done) == tokens.success)
        }
    }

    @Test("Tag text meets WCAG AA on the tag background")
    func tagContrast() {
        for (palette, isDark) in Self.modes {
            let tokens = HappyClawColorTokens.resolve(palette: palette, isDark: isDark)
            for layer in [HappyClawLayer.base, .raised] {
                let background = tokens.tagBackground.composited(over: tokens.layer(layer))
                #expect(tokens.tagForeground.contrastRatio(with: background) >= 4.5, "\(palette) \(isDark) \(layer)")
            }
        }
    }

    /// Muted text that misses AA on a layer today (4.41:1); kept for the same reason as above.
    private static let knownLowContrastMuted: Set<String> = [
        "paper-dark-raised",
        "paper-dark-overlay",
    ]

    @Test("Text colors meet WCAG AA on every layer")
    func textOnLayers() {
        var lowMuted: Set<String> = []
        for (palette, isDark) in Self.modes {
            let tokens = HappyClawColorTokens.resolve(palette: palette, isDark: isDark)
            for layer in HappyClawLayer.allCases {
                let background = tokens.layer(layer)
                #expect(tokens.textPrimary.contrastRatio(with: background) >= 7.0)
                #expect(tokens.textSecondary.contrastRatio(with: background) >= 4.5)
                let muted = tokens.textMuted.contrastRatio(with: background)
                if muted < 4.5 {
                    lowMuted.insert("\(palette.rawValue)-\(isDark ? "dark" : "light")-\(layer.rawValue)")
                }
                #expect(muted >= 4.0)
            }
        }
        #expect(lowMuted == Self.knownLowContrastMuted)
    }

    @Test("Layers keep their existing colors")
    func layersMapToExistingTokens() {
        for (palette, isDark) in Self.modes {
            let tokens = HappyClawColorTokens.resolve(palette: palette, isDark: isDark)
            #expect(tokens.layer(.base) == tokens.canvas)
            #expect(tokens.layer(.raised) == tokens.groupedCard)
            #expect(tokens.layer(.overlay) == tokens.elevated)
        }
    }

    @Test("Workspace icon glyph is legible on all eight colors")
    func workspaceColorContrast() {
        #expect(HappyClawWorkspaceColor.light.count == HappyClawWorkspaceColor.count)
        #expect(HappyClawWorkspaceColor.dark.count == HappyClawWorkspaceColor.count)
        #expect(Set(HappyClawWorkspaceColor.light.map(\.hex)).count == HappyClawWorkspaceColor.count)
        #expect(Set(HappyClawWorkspaceColor.dark.map(\.hex)).count == HappyClawWorkspaceColor.count)
        for color in HappyClawWorkspaceColor.light {
            #expect(HappyClawWorkspaceColor.glyph.contrastRatio(with: color) >= 4.5, "\(color.hex)")
        }
        // Dark fills are lighter; the glyph is a single bold letter (large text, AA 3:1).
        for color in HappyClawWorkspaceColor.dark {
            #expect(HappyClawWorkspaceColor.glyph.contrastRatio(with: color) >= 3.0, "\(color.hex)")
        }
    }

    @Test("Workspace color hash is stable, in range and spreads keys")
    func workspaceHashIsStable() {
        // Fixed expectations: the hash must not change between releases or launches.
        #expect(HappyClawWorkspaceColor.index(for: "") == 5)
        #expect(HappyClawWorkspaceColor.index(for: "web:main") == HappyClawWorkspaceColor.index(for: "web:main"))
        var used: Set<Int> = []
        for i in 0..<200 {
            let index = HappyClawWorkspaceColor.index(for: "workspace-\(i)")
            #expect((0..<HappyClawWorkspaceColor.count).contains(index))
            used.insert(index)
        }
        #expect(used.count == HappyClawWorkspaceColor.count)
        #expect(HappyClawWorkspaceColor.color(for: "a", isDark: false) == HappyClawWorkspaceColor.light[HappyClawWorkspaceColor.index(for: "a")])
        #expect(HappyClawWorkspaceColor.color(for: "a", isDark: true) == HappyClawWorkspaceColor.dark[HappyClawWorkspaceColor.index(for: "a")])
    }

    @Test("Workspace initial handles whitespace, lowercase, CJK and empty names")
    func workspaceInitial() {
        #expect(HappyClawWorkspaceColor.initial(of: "  ops") == "O")
        #expect(HappyClawWorkspaceColor.initial(of: "研究") == "研")
        #expect(HappyClawWorkspaceColor.initial(of: "") == "#")
        #expect(HappyClawWorkspaceColor.initial(of: " \n ") == "#")
    }

    @Test("Composited colors blend by alpha and stay opaque")
    func compositing() {
        let white = RGBColorToken(hex: "#FFFFFF")
        let black = RGBColorToken(hex: "#000000")
        #expect(black.withAlpha(0).composited(over: white).hex == "#FFFFFF")
        #expect(black.withAlpha(1).composited(over: white).hex == "#000000")
        let half = black.withAlpha(0.5).composited(over: white)
        #expect(half.hex == "#808080")
        #expect(half.alpha == 1)
        // Out-of-range alpha is clamped rather than producing invalid channels.
        #expect(black.withAlpha(2).composited(over: white).hex == "#000000")
        #expect(black.withAlpha(-1).composited(over: white).hex == "#FFFFFF")
    }

    @Test("Type roles map to Dynamic Type styles in descending size order")
    func typeRoles() {
        #expect(HappyClawTypeRole.title.textStyle == .headline)
        #expect(HappyClawTypeRole.body.textStyle == .body)
        #expect(HappyClawTypeRole.meta.textStyle == .subheadline)
        #expect(HappyClawTypeRole.section.textStyle == .footnote)
        #expect(HappyClawTypeRole.caption.textStyle == .caption)
        #expect(HappyClawTypeRole.micro.textStyle == .caption2)
        let sizes = [HappyClawTypeRole.title, .meta, .section, .caption, .micro].map(\.textStyle.basePointSize)
        #expect(sizes == sizes.sorted(by: >))
        #expect(Set(sizes).count == sizes.count)
    }

    @Test("Spacing and radius scales are fixed")
    func spacingAndRadius() {
        #expect(HappyClawSpacing.allCases.map(\.rawValue) == [4, 8, 12, 16, 24])
        #expect(HappyClawRadius.allCases.map(\.rawValue) == [6, 10, 14, 20])
    }
}
