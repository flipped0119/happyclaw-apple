import CoreGraphics
import Foundation

/// Symmetric vertical safe margins around the physical horizontal hinge crease
/// when a foldable device stands in Tabletop Posture (top reading pane / bottom input deck).
public struct HCDuoTabletopCreaseInsets: Equatable, Hashable, Sendable {
    public let primaryBottom: CGFloat
    public let secondaryTop: CGFloat

    public static let zero = HCDuoTabletopCreaseInsets(primaryBottom: 0, secondaryTop: 0)

    public init(primaryBottom: CGFloat, secondaryTop: CGFloat) {
        self.primaryBottom = primaryBottom.isFinite ? max(0, primaryBottom) : 0
        self.secondaryTop = secondaryTop.isFinite ? max(0, secondaryTop) : 0
    }
}

/// Pure-value policy governing iPhone Duo portrait half-fold Tabletop Posture detection
/// and horizontal physical-crease safe insets (zero SwiftUI/UIKit dependencies).
public enum HCDuoTabletopPosturePolicy: Sendable {
    /// Standard safe inset (pt) applied above and below the horizontal hinge crease.
    public static let standardCreaseInset: CGFloat = 12

    /// Tighter safe inset (pt) for shorter portrait containers (< 720pt tall).
    public static let compactCreaseInset: CGFloat = 8

    /// Container height threshold separating compact vs. standard horizontal crease insets.
    public static let standardCreaseHeightThreshold: CGFloat = 720

    /// Debug-only environment variable enabling simulated Tabletop Posture on simulators.
    public static let tabletopPostureDevEnvKey = "HAPPYCLAW_DEV_DUO_TABLETOP"

    /// Evaluates raw geometry + hinge eligibility for Tabletop Posture (without modal deferral).
    ///
    /// Requires:
    /// - `isRegularWidth == true` (unfolded foldable / regular display, never outer compact screen),
    /// - strictly portrait orientation (`height > width`, where the physical crease runs horizontally;
    ///   landscape/square `width >= height` belongs exclusively to Book Posture and never conflicts),
    /// - `hingeState.status == .partiallyOpen` or an explicit `forcedTabletopOverride`.
    public static func wantsTabletopPosture(
        isRegularWidth: Bool,
        width: CGFloat,
        height: CGFloat,
        hingeState: HCDuoHingeState,
        isBookPostureActive: Bool = false,
        forcedTabletopOverride: Bool = false
    ) -> Bool {
        guard !isBookPostureActive,
              isRegularWidth,
              width.isFinite,
              height.isFinite,
              width > 0,
              height > 0,
              height > width else {
            return false
        }
        return hingeState.status == .partiallyOpen || forcedTabletopOverride
    }

    /// Determines whether Chat should present Tabletop Posture (top conversation stream / bottom input deck),
    /// preserving `currentTabletopPosture` whenever an active modal presentation is mounted so hinge motion
    /// never abruptly tears down sheets or unsaved modal edits.
    public static func isTabletopPosture(
        isRegularWidth: Bool,
        width: CGFloat,
        height: CGFloat,
        hingeState: HCDuoHingeState,
        hasActiveModal: Bool = false,
        currentTabletopPosture: Bool = false,
        isBookPostureActive: Bool = false,
        forcedTabletopOverride: Bool = false
    ) -> Bool {
        // Active Book Posture strictly overrides modal/scroll deferral so Book and Tabletop
        // arrangement controllers can never be mounted concurrently.
        if isBookPostureActive {
            return false
        }
        let wants = wantsTabletopPosture(
            isRegularWidth: isRegularWidth,
            width: width,
            height: height,
            hingeState: hingeState,
            isBookPostureActive: false,
            forcedTabletopOverride: forcedTabletopOverride
        )
        return resolvedTabletopPosture(
            wantsTabletopPosture: wants,
            currentTabletopPosture: currentTabletopPosture,
            hasActiveModalPresentation: hasActiveModal
        )
    }

    /// Defers Tabletop Posture container swaps while an active modal presentation is mounted,
    /// reconciling cleanly once the modal dismisses.
    public static func resolvedTabletopPosture(
        wantsTabletopPosture: Bool,
        currentTabletopPosture: Bool,
        hasActiveModalPresentation: Bool
    ) -> Bool {
        hasActiveModalPresentation ? currentTabletopPosture : wantsTabletopPosture
    }

    /// Reads the `HAPPYCLAW_DEV_DUO_TABLETOP` debug override from the provided environment dictionary.
    /// Always returns `false` in Release builds.
    public static func isForcedTabletopModeEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        #if DEBUG
        return parseForcedTabletopEnv(environment)
        #else
        return false
        #endif
    }

    /// Pure parser for the debug Tabletop Posture environment flag (deterministic across build configs).
    public static func parseForcedTabletopEnv(_ environment: [String: String]) -> Bool {
        guard let raw = environment[tabletopPostureDevEnvKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return false
        }
        let lowered = raw.lowercased()
        return lowered != "0" && lowered != "false" && lowered != "no" && lowered != "off"
    }

    /// Safe vertical insets above and below the physical horizontal crease in Tabletop Posture
    /// (`8pt` for shorter containers `< 720pt`, `12pt` for standard unfolded portrait `>= 720pt`).
    public static func creaseInsets(
        isTabletopPosture: Bool = true,
        containerHeight: CGFloat
    ) -> HCDuoTabletopCreaseInsets {
        guard isTabletopPosture,
              containerHeight.isFinite,
              containerHeight > 0 else {
            return .zero
        }
        let inset = containerHeight >= standardCreaseHeightThreshold
            ? standardCreaseInset
            : compactCreaseInset
        return HCDuoTabletopCreaseInsets(primaryBottom: inset, secondaryTop: inset)
    }
}
