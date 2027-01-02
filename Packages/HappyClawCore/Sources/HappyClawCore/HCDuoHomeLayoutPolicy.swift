import CoreGraphics
import Foundation

/// Four-posture layout mode for the persistent UIKit foldable home container (`HCDuoHomeController`),
/// aligned with Alma's `DuoLayout`:
/// - `compact`: folded outer screen / narrow split / Slide Over (`width < 600pt` or compact trait)
/// - `tall`: unfolded portrait regular window (full-width detail + floating Liquid Glass overlay drawer)
/// - `wide`: unfolded landscape / iPad regular window (full-width detail + floating Liquid Glass overlay drawer)
/// - `book`: unfolded half-open Book Posture (`UIArrangementViewController(.split)` along physical crease)
public enum HCDuoHomeMode: String, Equatable, Hashable, Sendable, CaseIterable {
    case compact
    case tall
    case wide
    case book

    /// True when the container is in a landscape/side-by-side posture (`wide` or `book`).
    public var isSideBySide: Bool {
        self == .wide || self == .book
    }

    /// True when panes are hosted inside iOS 27.1+ `UIArrangementViewController(.split)`.
    public var usesBookArrangement: Bool {
        self == .book
    }

    /// True when the sidebar presents as a floating overlay drawer over a full-width detail pane
    /// (zero `UISplitViewController`, zero detail column compression).
    public var usesOverlayDrawer: Bool {
        self == .tall || self == .wide
    }

    /// Retained semantic alias for tall regular windows.
    public var usesOverlaySidebar: Bool {
        self == .tall
    }

    /// Retained semantic alias for wide flat regular windows.
    public var usesTileSidebar: Bool {
        self == .wide
    }
}

/// Platform-neutral presentation behavior for `HCDuoHomeController`.
///
/// On iOS/iPadOS/Duo, flat regular modes (`tall` & `wide`) both render the sidebar as a floating
/// overlay drawer over a 100%-width detail canvas (never mounting `UISplitViewController`).
public enum HCDuoSplitBehaviorKind: String, Equatable, Hashable, Sendable {
    case overlay
    case tile
}

/// Presentation-layer transform delta animating a live pane from its previous container frame
/// into its newly laid-out target frame without mutating the view's own `bounds` or `transform`.
public struct HCDuoGlideDelta: Equatable, Hashable, Sendable {
    public let dx: CGFloat
    public let dy: CGFloat
    public let scaleX: CGFloat
    public let scaleY: CGFloat

    public init(dx: CGFloat, dy: CGFloat, scaleX: CGFloat, scaleY: CGFloat) {
        self.dx = dx
        self.dy = dy
        self.scaleX = scaleX
        self.scaleY = scaleY
    }
}

/// Pure-value state machine and layout math for `HCDuoHomeController` (zero SwiftUI/UIKit imports).
public enum HCDuoHomeLayoutPolicy: Sendable {
    /// Native iOS 27 / 1Password-aligned SF Symbol used for the sidebar expand/collapse glass button.
    public static let sidebarToggleSymbolName = "sidebar.leading"

    /// Minimum measured container width (pt) required to stay in regular drawer/book modes.
    /// Rejects iPhone Duo fold transients (e.g. `466×678pt`) where `horizontalSizeClass` lags by one frame (FLP-499).
    public static let minRegularContainerWidth: CGFloat = 600

    /// Near-square dead-band (pt) retaining the previous regular tall/wide orientation across rounding boundaries.
    public static let nearSquareHysteresisPoints: CGFloat = 16

    /// Floating overlay drawer sizing bounds (pt).
    public static let defaultMinColumnWidth: CGFloat = 280
    public static let defaultMaxColumnWidth: CGFloat = 340
    public static let defaultPreferredColumnWidth: CGFloat = 316
    public static let drawerEdgeInset: CGFloat = 10
    public static let drawerCornerRadius: CGFloat = 26
    public static let drawerMaxWidthFraction: CGFloat = 0.82
    public static let drawerOpenEdgeZoneWidth: CGFloat = 36
    public static let drawerCloseGrabberMargin: CGFloat = 28

    /// Floating overlay drawer Liquid Glass & dim scrim tuning (FLP-533).
    /// Pure native `UIGlassEffect(style: .regular)` uses zero opaque tint (`nil`) so the chat canvas
    /// refracts naturally through the drawer; light scrim stays crisp & airy (`0.14`) while dark
    /// scrim (`0.32`) grounds focus without muddying the glass.
    public static let drawerLightScrimAlpha: CGFloat = 0.14
    public static let drawerDarkScrimAlpha: CGFloat = 0.32
    public static let drawerNativeGlassTintAlpha: CGFloat = 0

    /// Returns the dim scrim alpha behind the open floating overlay drawer.
    public static func drawerScrimAlpha(isDark: Bool) -> CGFloat {
        isDark ? drawerDarkScrimAlpha : drawerLightScrimAlpha
    }

    /// True when the floating overlay drawer uses iOS 26+ native `UIGlassEffect` chrome
    /// (native specular edge & shadow, zero manual border/drop shadow, nil opaque tint).
    public static func drawerUsesNativeGlassChrome(
        reduceTransparency: Bool,
        reduceGlassEffects: Bool,
        supportsNativeGlass: Bool
    ) -> Bool {
        !reduceTransparency && !reduceGlassEffects && supportsNativeGlass
    }

    /// Leading & top safe-area insets for the top-leading collapsed sidebar expand button (`sidebar.leading`).
    /// - When a vertical system toolbar is active (unfolded Duo landscape, `safeAreaInsets.top == 0`),
    ///   `20pt` aligns the 44pt glass button with `ChatTitleCapsule` (`y = 20...64`).
    /// - When the status bar sits at the top (unfolded Duo portrait `669×951` & iPad, where
    ///   `safeAreaInsets.top` already clears the status bar), `5pt` aligns the 44pt button vertically
    ///   on the navigation bar midline alongside `ChatTitleCapsule` instead of dropping below it (FLP-533).
    public static let collapsedSidebarButtonLeadingPadding: CGFloat = 16

    public static func collapsedSidebarButtonTopPadding(hasVerticalToolbar: Bool) -> CGFloat {
        hasVerticalToolbar ? 20 : 5
    }

    /// On regular windows without a vertical system toolbar (unfolded Duo portrait `669×951` and iPad),
    /// placing the collapsed sidebar expand button (`sidebar.leading`) inside the Chat navigation bar's
    /// `.topBarLeading` slot aligns it pixel-perfectly on the same horizontal midline as `ChatTitleCapsule`
    /// without dropping below the navigation bar. When iOS 27 relocates navigation bar items into a
    /// vertical side toolbar (unfolded Duo landscape `951×669`), the top-leading overlay keeps `sidebar.leading`
    /// anchored on the top-left instead of migrating into the trailing rail (FLP-533).
    public static func usesChatToolbarExpandButton(
        hasVerticalToolbar: Bool,
        isChatSection: Bool
    ) -> Bool {
        !hasVerticalToolbar && isChatSection
    }

    /// Interactive drag settlement thresholds for the floating overlay drawer.
    public static let drawerCommitVelocityThreshold: CGFloat = 360
    public static let drawerCommitProgressThreshold: CGFloat = 0.35

    /// Minimum positional/scale delta required to run a presentation-layer glide spring animation.
    public static let glidePositionEpsilon: CGFloat = 0.5
    public static let glideScaleEpsilon: CGFloat = 0.005

    /// Resolves the active `HCDuoHomeMode` from live container geometry, trait class, and Book Posture state.
    ///
    /// When `preserveCommittedBookArrangement` is `true` and `isBookPosture` remains `true` on a regular
    /// (`>= 600pt`) container, keeps `.book` active even across wide → tall rotations so active IME/modal
    /// deferral in the owning shell is never bypassed by geometry-driven reparenting. Narrow (`< 600pt`)
    /// or compact transitions still converge to `.compact` unconditionally.
    public static func resolveMode(
        size: CGSize,
        isRegularWidth: Bool,
        isBookPosture: Bool,
        supportsBookArrangement: Bool = true,
        previousMode: HCDuoHomeMode? = nil,
        preserveCommittedBookArrangement: Bool = false
    ) -> HCDuoHomeMode {
        guard isRegularWidth,
              size.width.isFinite,
              size.height.isFinite,
              size.width >= minRegularContainerWidth,
              size.height > 0 else {
            return .compact
        }

        let isWide: Bool
        if abs(size.width - size.height) < nearSquareHysteresisPoints,
           let previousMode,
           previousMode != .compact {
            isWide = previousMode.isSideBySide
        } else {
            isWide = size.width >= size.height
        }

        if !isWide {
            if preserveCommittedBookArrangement && isBookPosture && supportsBookArrangement {
                return .book
            }
            return .tall
        }
        if isBookPosture && supportsBookArrangement {
            return .book
        }
        return .wide
    }

    /// Maps `HCDuoHomeMode` to split behavior. In the zero-`UISplitViewController` overlay-drawer
    /// architecture, regular non-book modes always overlay the sidebar without compressing detail.
    public static func splitBehavior(for mode: HCDuoHomeMode) -> HCDuoSplitBehaviorKind {
        _ = mode
        return .overlay
    }

    /// True when switching between the floating overlay drawer and `UIArrangementViewController(.split)`
    /// requires reparenting the live primary/secondary panes (capturing frames + running spring glide).
    public static func shouldMigratePanes(
        from previousMode: HCDuoHomeMode,
        to nextMode: HCDuoHomeMode
    ) -> Bool {
        previousMode.usesBookArrangement != nextMode.usesBookArrangement
    }

    /// True when an incoming `viewWillTransition(to:with:)` size is narrower than the regular threshold
    /// (e.g. Duo folding from `951×669` to `466×678`).
    public static func shouldCollapseForNarrowTransition(targetSize: CGSize) -> Bool {
        guard targetSize.width.isFinite, targetSize.height.isFinite else { return true }
        return targetSize.width < minRegularContainerWidth
    }

    /// Resolves the floating overlay drawer width (pt) clamped cleanly to `[minWidth, maxWidth]`
    /// and capped to `drawerMaxWidthFraction` of the container so narrow windows always leave a
    /// visible scrim strip for one-tap dismissal.
    public static func floatingDrawerWidth(
        requestedWidth: CGFloat,
        containerWidth: CGFloat,
        minWidth: CGFloat = defaultMinColumnWidth,
        maxWidth: CGFloat = defaultMaxColumnWidth
    ) -> CGFloat {
        let lower = minWidth.isFinite && minWidth > 0 ? minWidth : defaultMinColumnWidth
        let upper = max(lower, maxWidth.isFinite && maxWidth > 0 ? maxWidth : defaultMaxColumnWidth)
        let candidate = requestedWidth.isFinite && requestedWidth > 0 ? requestedWidth : defaultPreferredColumnWidth
        var resolved = min(max(candidate.rounded(), lower), upper)
        if containerWidth.isFinite, containerWidth > 0 {
            let maxAllowed = max(220, floor((containerWidth - drawerEdgeInset * 2) * drawerMaxWidthFraction))
            resolved = min(resolved, maxAllowed)
        }
        return resolved
    }

    /// Backward-compatible alias for single finite column width calculation.
    public static func safePrimaryColumnWidth(
        requestedWidth: CGFloat,
        containerWidth: CGFloat,
        minColumnWidth: CGFloat = defaultMinColumnWidth,
        maxColumnWidth: CGFloat = defaultMaxColumnWidth
    ) -> CGFloat {
        floatingDrawerWidth(
            requestedWidth: requestedWidth,
            containerWidth: containerWidth,
            minWidth: minColumnWidth,
            maxWidth: maxColumnWidth
        )
    }

    /// Decides whether an interactive floating drawer drag should settle open (`true`) or closed (`false`).
    /// `logicalVelocity` is positive toward the open direction (leading → trailing in LTR, inverted in RTL).
    public static func drawerShouldSettleOpen(
        progress: CGFloat,
        logicalVelocity: CGFloat
    ) -> Bool {
        let clampedProgress = progress.isFinite ? min(max(progress, 0), 1) : 0
        let velocity = logicalVelocity.isFinite ? logicalVelocity : 0
        if velocity >= drawerCommitVelocityThreshold {
            return true
        }
        if velocity <= -drawerCommitVelocityThreshold {
            return false
        }
        return clampedProgress >= drawerCommitProgressThreshold
    }

    /// Computes the affine translation + scale delta needed to start a presentation-layer glide
    /// from `previous` into `target`, or `nil` if the frames are degenerate or effectively unchanged.
    public static func glideTransformDelta(
        from previous: CGRect,
        to target: CGRect
    ) -> HCDuoGlideDelta? {
        guard previous.origin.x.isFinite,
              previous.origin.y.isFinite,
              previous.width.isFinite,
              previous.height.isFinite,
              target.origin.x.isFinite,
              target.origin.y.isFinite,
              target.width.isFinite,
              target.height.isFinite,
              previous.width > 0,
              previous.height > 0,
              target.width > 0,
              target.height > 0 else {
            return nil
        }

        let dx = previous.midX - target.midX
        let dy = previous.midY - target.midY
        let scaleX = previous.width / target.width
        let scaleY = previous.height / target.height
        guard dx.isFinite, dy.isFinite, scaleX.isFinite, scaleY.isFinite else {
            return nil
        }
        let hasMeaningfulDelta = abs(dx) > glidePositionEpsilon
            || abs(dy) > glidePositionEpsilon
            || abs(scaleX - 1) > glideScaleEpsilon
            || abs(scaleY - 1) > glideScaleEpsilon
        guard hasMeaningfulDelta else {
            return nil
        }
        return HCDuoGlideDelta(dx: dx, dy: dy, scaleX: scaleX, scaleY: scaleY)
    }
}
