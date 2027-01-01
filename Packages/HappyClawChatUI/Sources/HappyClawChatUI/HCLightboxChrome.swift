import SwiftUI
import HappyClawDesignSystem

/// Pure Alma-parity interaction & memory policy for the full-screen image lightbox.
public enum HCLightboxInteractionPolicy {
    /// Maximum zoom scale at which vertical pull-down dismiss is permitted.
    public static let pullDismissMaxZoomScale: CGFloat = 1.01
    /// Zoom scale above which chrome auto-hides and high-res sharpening activates.
    public static let zoomChromeHideThreshold: CGFloat = 1.05
    /// Vertical pull distance (pt) that commits dismiss on release.
    public static let pullDismissDistanceThreshold: CGFloat = 110
    /// Vertical downward velocity (pt/s) that commits dismiss on release.
    public static let pullDismissVelocityThreshold: CGFloat = 700
    /// Full-progress vertical pull distance (pt) for backdrop fade & scale shrink.
    public static let pullProgressDistance: CGFloat = 260
    /// Maximum dimension (px) for zoomed-in high-res sharpening decode.
    public static let sharpenedMaxDimension: Int = 6_144
    /// Default page-level decode cap (px) for 1× lightbox viewing.
    public static let pageMaxDimension: Int = 2_048

    public nonisolated static func canPullToDismiss(zoomScale: CGFloat) -> Bool {
        zoomScale.isFinite && zoomScale <= pullDismissMaxZoomScale
    }

    public nonisolated static func shouldAutoHideChrome(zoomScale: CGFloat) -> Bool {
        zoomScale.isFinite && zoomScale > zoomChromeHideThreshold
    }

    public nonisolated static func shouldSharpenForZoom(zoomScale: CGFloat) -> Bool {
        zoomScale.isFinite && zoomScale > zoomChromeHideThreshold
    }

    public nonisolated static func pullProgress(forDragHeight dy: CGFloat) -> CGFloat {
        guard dy.isFinite else { return 0 }
        return min(1, max(0, abs(dy) / pullProgressDistance))
    }

    public nonisolated static func backdropOpacity(forDragHeight dy: CGFloat) -> Double {
        1.0 - Double(pullProgress(forDragHeight: dy)) * 0.85
    }

    public nonisolated static func contentScale(forDragHeight dy: CGFloat) -> CGFloat {
        1.0 - pullProgress(forDragHeight: dy) * 0.18
    }

    public nonisolated static func shouldDismiss(translationY: CGFloat, velocityY: CGFloat) -> Bool {
        guard translationY.isFinite, velocityY.isFinite else { return false }
        return translationY > pullDismissDistanceThreshold || (translationY > 36 && velocityY > pullDismissVelocityThreshold)
    }

    public nonisolated static func shouldShowChrome(
        manuallyHidden: Bool,
        zoomScale: CGFloat,
        dragHeight: CGFloat
    ) -> Bool {
        !manuallyHidden && !shouldAutoHideChrome(zoomScale: zoomScale) && pullProgress(forDragHeight: dragHeight) <= 0.05
    }

    /// Returns the IDs of the active page and its immediate neighbors (`index - radius ... index + radius`)
    /// so gallery memory stays bounded to at most 3 full-size pages regardless of total gallery length.
    public nonisolated static func retainedPageIDs<Item: Identifiable>(
        items: [Item],
        currentIndex: Int,
        radius: Int = 1
    ) -> Set<Item.ID> {
        guard !items.isEmpty else { return [] }
        let clamped = min(max(currentIndex, 0), items.count - 1)
        let r = max(0, radius)
        let lower = max(0, clamped - r)
        let upper = min(items.count - 1, clamped + r)
        return Set(items[lower...upper].map(\.id))
    }
}

/// 44pt icon label used inside circular native `.glass` lightbox toolbar buttons.
///
/// When `includesGlassSurface` is `false` (default when paired with `.hcLightboxGlassButtonStyle()`),
/// the outer `Button` / `ShareLink` supplies the native circular Liquid Glass surface. Pass
/// `includesGlassSurface: true` only for non-button static badges/placeholders.
public struct HCLightboxIconLabel: View {
    public let systemName: String
    public let includesGlassSurface: Bool

    public init(systemName: String, includesGlassSurface: Bool = false) {
        self.systemName = systemName
        self.includesGlassSurface = includesGlassSurface
    }

    public var body: some View {
        if includesGlassSurface {
            Image(systemName: systemName)
                .hcFont(.body, weight: .semibold)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                .foregroundStyle(.white)
                .frame(width: HCLightboxLayout.buttonSize, height: HCLightboxLayout.buttonSize)
                .contentShape(Circle())
                .hcLiquidGlass(in: Circle(), interactive: true)
        } else {
            Image(systemName: systemName)
                .hcFont(.body, weight: .semibold)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .contentShape(Circle())
        }
    }
}

/// Applies native iOS 26 / macOS 26 `.buttonStyle(.glass).buttonBorderShape(.circle)` inside a
/// dark lightbox overlay, with a high-contrast dark circular fallback under Reduce Transparency
/// or pre-26 OS versions so white glyphs are never rendered on a light/white surface.
public struct HCLightboxGlassButtonModifier: ViewModifier {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init() {}

    private var usesOpaqueFallback: Bool {
        HCLiquidGlassModifier<Circle>.shouldUseOpaqueFallback(
            reduceTransparency: reduceTransparency,
            reduceGlassEffects: palette.reduceGlassEffects
        )
    }

    public func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            if usesOpaqueFallback {
                darkFallbackButton(content)
            } else {
                content
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .tint(.white)
                    .environment(\.colorScheme, .dark)
            }
        } else {
            darkFallbackButton(content)
        }
        #else
        darkFallbackButton(content)
        #endif
    }

    private func darkFallbackButton(_ content: Content) -> some View {
        content
            .buttonStyle(HCLightboxDarkCircleFallbackButtonStyle())
            .environment(\.colorScheme, .dark)
    }
}

/// Custom fallback button style for Reduce Transparency / pre-26 OS so the full 44×44 circular
/// surface is part of the button's interactive hit area (never stuck on a 28pt inner icon).
private struct HCLightboxDarkCircleFallbackButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: HCLightboxLayout.buttonSize, minHeight: HCLightboxLayout.buttonSize)
            .background(
                Circle()
                    .fill(Color(white: configuration.isPressed ? 0.24 : 0.14))
                    .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 0.5))
            )
            .contentShape(Circle())
    }
}

public extension View {
    func hcLightboxGlassButtonStyle() -> some View {
        modifier(HCLightboxGlassButtonModifier())
    }
}

public enum HCLightboxLayout {
    /// Minimum tap target; the bar sits below the safe area, never in the status bar / Dynamic Island.
    public static let buttonSize: CGFloat = 44
    public static let barPadding: CGFloat = 12
    /// How long the "loaded original" pill stays before fading.
    public static let doneStatusSeconds: Double = 2.5
    public static let pageIndicatorIdentifier = "hc-lightbox-page-indicator"
}

/// Text shown in the bottom pill of an image viewer.
public enum HCLightboxStatus: Equatable, Sendable {
    case loading(String)
    /// Brief confirmation; fades after `HCLightboxLayout.doneStatusSeconds`.
    case done(String)
    /// Persistent caption (Markdown alt text).
    case caption(String)

    public var text: String {
        switch self {
        case .loading(let t), .done(let t), .caption(let t): t
        }
    }

    public var fadesOut: Bool { if case .done = self { true } else { false } }
}

private struct HCLightboxChrome<Actions: View>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let status: HCLightboxStatus?
    let pageIndicator: String?
    let isChromeVisible: Bool
    let dismiss: () -> Void
    @ViewBuilder let actions: () -> Actions
    @State private var visibleStatus: HCLightboxStatus?

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                HCGlassEffectGroup(spacing: 10) {
                    HStack(spacing: 10) {
                        Button(action: dismiss) {
                            Image(systemName: "xmark")
                                .hcFont(.body, weight: .semibold)
                                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                        }
                        .hcLightboxGlassButtonStyle()
                        .frame(minWidth: HCLightboxLayout.buttonSize, minHeight: HCLightboxLayout.buttonSize)
                        .accessibilityLabel("关闭图片预览")
                        .keyboardShortcut(.cancelAction)

                        if let pageIndicator, !pageIndicator.isEmpty {
                            Text(pageIndicator)
                                .hcFont(.meta, weight: .semibold)
                                .monospacedDigit()
                                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(minHeight: 36)
                                .hcLiquidGlass(in: Capsule(), interactive: false)
                                .contentTransition(.numericText())
                                .accessibilityIdentifier(HCLightboxLayout.pageIndicatorIdentifier)
                                .accessibilityLabel("图片 \(pageIndicator)")
                        }
                        Spacer(minLength: 8)
                        actions()
                    }
                }
                .padding(.horizontal, HCLightboxLayout.barPadding)
                .padding(.vertical, 8)
                .opacity(isChromeVisible ? 1 : 0)
                .allowsHitTesting(isChromeVisible)
                .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: isChromeVisible)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ZStack {
                    if let visibleStatus {
                        HStack(spacing: 8) {
                            switch visibleStatus {
                            case .loading: ProgressView().controlSize(.small).tint(.white)
                            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            case .caption: EmptyView()
                            }
                            Text(visibleStatus.text)
                                .hcFont(.meta, weight: .medium)
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .hcLiquidGlass(in: Capsule(), interactive: false)
                        .transition(.opacity)
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.bottom, 12)
                .padding(.horizontal, 24)
                .opacity(isChromeVisible ? 1 : 0)
                .allowsHitTesting(isChromeVisible)
                .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: isChromeVisible)
            }
            .environment(\.colorScheme, .dark)
            #if canImport(UIKit)
            .statusBarHidden(!isChromeVisible)
            #endif
            .onAppear { visibleStatus = status }
            .task(id: status) {
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) { visibleStatus = status }
                guard let status, status.fadesOut else { return }
                try? await Task.sleep(for: .seconds(HCLightboxLayout.doneStatusSeconds))
                guard !Task.isCancelled else { return }
                withAnimation(HCMotion.resolve(HCMotion.zoom, reduceMotion: reduceMotion)) { visibleStatus = nil }
            }
    }
}

extension View {
    /// Full-screen image viewer chrome: a close button, optional multi-image page pill, and actions
    /// as 44pt native glass circle buttons below the safe area, plus a status pill above the bottom safe area.
    public func hcLightboxChrome<Actions: View>(
        status: HCLightboxStatus?,
        pageIndicator: String? = nil,
        isChromeVisible: Bool = true,
        dismiss: @escaping () -> Void,
        @ViewBuilder actions: @escaping () -> Actions
    ) -> some View {
        modifier(HCLightboxChrome(
            status: status,
            pageIndicator: pageIndicator,
            isChromeVisible: isChromeVisible,
            dismiss: dismiss,
            actions: actions
        ))
    }
}
