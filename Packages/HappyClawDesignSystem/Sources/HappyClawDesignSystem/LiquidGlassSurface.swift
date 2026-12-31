import SwiftUI
import HappyClawDesignTokens

/// Apple iOS 26 Liquid Glass surface modifier for floating chrome controls
/// (navigation pills, toolbar buttons, floating composer, floating tab bar).
///
/// Follows Apple HIG layering:
/// - Uses native `.glassEffect(.regular.interactive(), in: shape)` on iOS 26 / Xcode 26+ SDK.
/// - Respects `accessibilityReduceTransparency` with a crisp elevated paper surface fallback.
/// - Never apply to dense reading prose or stacked content lists (use `HCPaperCard` instead).
public struct HCLiquidGlassModifier<S: Shape>: ViewModifier {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let shape: S
    let interactive: Bool
    let tinted: Bool

    public init(shape: S, interactive: Bool = true, tinted: Bool = false) {
        self.shape = shape
        self.interactive = interactive
        self.tinted = tinted
    }

    public nonisolated static func shouldUseOpaqueFallback(
        reduceTransparency: Bool,
        reduceGlassEffects: Bool
    ) -> Bool {
        reduceTransparency || reduceGlassEffects
    }

    private var usesOpaqueFallback: Bool {
        Self.shouldUseOpaqueFallback(
            reduceTransparency: reduceTransparency,
            reduceGlassEffects: palette.reduceGlassEffects
        )
    }

    public func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .environment(\.colorScheme, palette.isDark ? .dark : .light)
                .foregroundStyle(palette.textPrimary)
                .glassEffect(usesOpaqueFallback ? .identity : resolvedNativeGlass, in: shape)
                .background {
                    if usesOpaqueFallback {
                        opaqueFallbackBackground
                    }
                }
        } else {
            content
                .environment(\.colorScheme, palette.isDark ? .dark : .light)
                .foregroundStyle(palette.textPrimary)
                .background {
                    if usesOpaqueFallback {
                        opaqueFallbackBackground
                    } else {
                        legacyGlassBackground
                    }
                }
        }
        #else
        content
            .environment(\.colorScheme, palette.isDark ? .dark : .light)
            .foregroundStyle(palette.textPrimary)
            .background {
                if usesOpaqueFallback {
                    opaqueFallbackBackground
                } else {
                    legacyGlassBackground
                }
            }
        #endif
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, macOS 26.0, *)
    private var resolvedNativeGlass: Glass {
        var glass = Glass.regular
        if tinted {
            glass = glass.tint(palette.accent.opacity(0.22))
        }
        if interactive {
            glass = glass.interactive()
        }
        return glass
    }
    #endif

    private var opaqueFallbackBackground: some View {
        shape.fill(palette.elevated)
            .overlay { shape.fill(tinted ? palette.accentSoft : Color.clear) }
            .overlay { shape.stroke(palette.border, lineWidth: 0.75) }
            .shadow(color: Color.black.opacity(palette.isDark ? 0.35 : 0.08), radius: 12, y: 4)
    }

    private var legacyGlassBackground: some View {
        shape
            .fill(.ultraThinMaterial)
            .overlay {
                shape.fill(
                    tinted
                        ? palette.accent.opacity(palette.isDark ? 0.22 : 0.12)
                        : palette.elevated.opacity(palette.isDark ? 0.38 : 0.56)
                )
            }
            .overlay {
                shape.stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(palette.isDark ? 0.12 : 0.72),
                            palette.border.opacity(0.65),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.9
                )
            }
            .shadow(
                color: Color.black.opacity(palette.isDark ? 0.36 : 0.09),
                radius: 16,
                y: 6
            )
    }
}

/// Preset minimum radii for concentric surfaces so iOS 26 / iOS 27.1 (including iPhone Duo)
/// align corners with container concentricity via `ConcentricRectangle`.
public enum HCConcentricRadius: Sendable {
    case medium   // minimum 18pt
    case large    // minimum 22pt
    case composer // minimum 26pt

    var fallbackCornerRadius: CGFloat {
        switch self {
        case .medium: return 18
        case .large: return 22
        case .composer: return 26
        }
    }
}

/// Groups adjacent Liquid Glass controls into a shared optical refraction container on iOS 26+
/// so floating buttons and docks visually merge and share specular highlights.
public struct HCGlassEffectGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    public init(spacing: CGFloat = 12, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    public var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

public extension View {
    /// Apply Apple iOS 26 Liquid Glass styling to floating navigation/control surfaces.
    func hcLiquidGlass<S: Shape>(
        in shape: S = Capsule(),
        interactive: Bool = true,
        tinted: Bool = false
    ) -> some View {
        modifier(HCLiquidGlassModifier(shape: shape, interactive: interactive, tinted: tinted))
    }

    /// Apply Liquid Glass using iOS 26 `ConcentricRectangle` when available so floating panels
    /// match display/container corner concentricity on iPhone Duo and iPad.
    @ViewBuilder
    func hcConcentricLiquidGlass(
        radius: HCConcentricRadius = .composer,
        interactive: Bool = true,
        tinted: Bool = false
    ) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            switch radius {
            case .medium:
                modifier(HCLiquidGlassModifier(
                    shape: ConcentricRectangle(corners: .concentric(minimum: 18), isUniform: true),
                    interactive: interactive,
                    tinted: tinted
                ))
            case .large:
                modifier(HCLiquidGlassModifier(
                    shape: ConcentricRectangle(corners: .concentric(minimum: 22), isUniform: true),
                    interactive: interactive,
                    tinted: tinted
                ))
            case .composer:
                modifier(HCLiquidGlassModifier(
                    shape: ConcentricRectangle(corners: .concentric(minimum: 26), isUniform: true),
                    interactive: interactive,
                    tinted: tinted
                ))
            }
        } else {
            modifier(HCLiquidGlassModifier(
                shape: RoundedRectangle(cornerRadius: radius.fallbackCornerRadius, style: .continuous),
                interactive: interactive,
                tinted: tinted
            ))
        }
        #else
        modifier(HCLiquidGlassModifier(
            shape: RoundedRectangle(cornerRadius: radius.fallbackCornerRadius, style: .continuous),
            interactive: interactive,
            tinted: tinted
        ))
        #endif
    }

    /// Enables iOS 26 soft scroll-edge blur so scrolled content refracts smoothly behind
    /// floating Liquid Glass toolbars and bottom composer docks.
    @ViewBuilder
    func hcSoftScrollEdge() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Applies soft scroll-edge blur only on the bottom edge (composer dock) while keeping the top
    /// edge `.automatic` so standard navigation bars and glass title capsules never stack a second blur.
    @ViewBuilder
    func hcBottomSoftScrollEdge() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            self
                .scrollEdgeEffectStyle(.automatic, for: .top)
                .scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Frosted fade under the navigation bar, shown only while content is scrolled beneath it.
    /// iOS/macOS 26 draw nothing here: `hcSoftScrollEdge()` lets the system blur the top edge
    /// only when content sits under the bar, like native apps. Earlier systems (and builds
    /// without the 26 SDK, where `hcSoftScrollEdge()` is a no-op) show a lightweight top material
    /// fade without `GeometryReader` safe-area reads. Never takes touches.
    @ViewBuilder
    func hcTopScrollEdgeBlur(isContentUnderBar: Bool, extraHeight: CGFloat = 22) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            self
        } else {
            overlay(alignment: .top) {
                HCTopScrollEdgeOverlay(isContentUnderBar: isContentUnderBar, extraHeight: extraHeight)
            }
        }
        #else
        overlay(alignment: .top) {
            HCTopScrollEdgeOverlay(isContentUnderBar: isContentUnderBar, extraHeight: extraHeight)
        }
        #endif
    }

    /// Interactive translucent glass capsule pill used inside floating Liquid Glass docks
    /// (such as model selector and steer/reasoning mode toggles).
    func hcGlassPillToggle(isActive: Bool) -> some View {
        modifier(HCGlassPillToggleModifier(isActive: isActive))
    }

    /// Clean warm paper surface for content cards, lists, and settings groups (non-glass layer).
    func hcPaperCard(cornerRadius: CGFloat = HappyClawMetrics.cornerMedium) -> some View {
        modifier(HCPaperCardModifier(cornerRadius: cornerRadius))
    }

    /// Paper card using iOS 26 `ConcentricRectangle` so hero cards (such as login) align
    /// cleanly with outer/unfolded container corner radii on iPhone Duo.
    @ViewBuilder
    func hcConcentricPaperCard(radius: HCConcentricRadius = .large) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            switch radius {
            case .medium:
                modifier(HCConcentricPaperCardModifier(
                    shape: ConcentricRectangle(corners: .concentric(minimum: 18), isUniform: true)
                ))
            case .large:
                modifier(HCConcentricPaperCardModifier(
                    shape: ConcentricRectangle(corners: .concentric(minimum: 22), isUniform: true)
                ))
            case .composer:
                modifier(HCConcentricPaperCardModifier(
                    shape: ConcentricRectangle(corners: .concentric(minimum: 24), isUniform: true)
                ))
            }
        } else {
            modifier(HCPaperCardModifier(cornerRadius: radius.fallbackCornerRadius))
        }
        #else
        modifier(HCPaperCardModifier(cornerRadius: radius.fallbackCornerRadius))
        #endif
    }
}

private struct HCConcentricPaperCardModifier<S: Shape>: ViewModifier {
    @Environment(\.hcPalette) private var palette
    let shape: S

    func body(content: Content) -> some View {
        content
            .background(
                shape
                    .fill(palette.elevated)
                    .overlay(
                        shape.stroke(palette.border.opacity(palette.isDark ? 0.55 : 0.85), lineWidth: 0.75)
                    )
                    .shadow(
                        color: Color.black.opacity(palette.isDark ? 0.14 : 0.035),
                        radius: 8,
                        y: 2
                    )
            )
    }
}

private struct HCGlassPillToggleModifier: ViewModifier {
    @Environment(\.hcPalette) private var palette
    let isActive: Bool

    func body(content: Content) -> some View {
        content
            .font(.caption.weight(.medium))
            .foregroundStyle(isActive ? palette.accent : palette.textSecondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(
                        isActive
                            ? palette.accent.opacity(palette.isDark ? 0.22 : 0.13)
                            : (palette.isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.045))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isActive
                                    ? palette.accent.opacity(palette.isDark ? 0.48 : 0.34)
                                    : (palette.isDark ? Color.white.opacity(0.14) : palette.border.opacity(0.8)),
                                lineWidth: 0.75
                            )
                    )
            )
    }
}

private struct HCTopScrollEdgeOverlay: View {
    let isContentUnderBar: Bool
    let extraHeight: CGFloat

    var body: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .frame(height: extraHeight)
            .ignoresSafeArea(edges: .top)
            .mask {
                LinearGradient(
                    colors: [.black, .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea(edges: .top)
            }
            .opacity(isContentUnderBar ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct HCPaperCardModifier: ViewModifier {
    @Environment(\.hcPalette) private var palette
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(palette.elevated)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(palette.border.opacity(palette.isDark ? 0.55 : 0.85), lineWidth: 0.75)
                    )
                    .shadow(
                        color: Color.black.opacity(palette.isDark ? 0.14 : 0.035),
                        radius: 8,
                        y: 2
                    )
            )
    }
}
