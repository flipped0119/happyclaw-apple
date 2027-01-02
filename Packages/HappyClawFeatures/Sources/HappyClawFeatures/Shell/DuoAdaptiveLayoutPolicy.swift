import SwiftUI
import HappyClawCore

/// Both regular postures use the same scene selection and split navigation container.
public enum HCDuoWindowPosture: String, Equatable, Hashable, Sendable, CaseIterable {
    case compact
    case tallRegular
    case wideRegular
}

public enum HCDuoAdaptiveLayoutPolicy: Equatable, Sendable {
    public static func == (lhs: Self, rhs: Self) -> Bool { switch lhs {} }

    public static func posture(
        width: CGFloat, height: CGFloat, isRegularWidth: Bool
    ) -> HCDuoWindowPosture {
        guard isRegularWidth, width.isFinite, height.isFinite, width > 0, height > 0 else {
            return .compact
        }
        return width >= height ? .wideRegular : .tallRegular
    }

    /// Quantize the signed difference into tall, near-square and wide. Retain the
    /// last regular direction within 16pt of square, even across rounding boundaries.
    public static func quantizedPosture(
        size: CGSize, isRegularWidth: Bool, previous: HCDuoWindowPosture? = nil
    ) -> HCDuoWindowPosture {
        let raw = posture(
            width: size.width, height: size.height, isRegularWidth: isRegularWidth
        )
        guard raw != .compact, abs(size.width - size.height) < 16,
              let previous, previous != .compact else { return raw }
        return previous
    }

    public static func hidesBottomTabBarInChat(
        posture: HCDuoWindowPosture, hasActiveSession: Bool
    ) -> Bool {
        hidesBottomTabBarInChat(posture: posture, hasActiveSession: hasActiveSession, wideWindowConflict: false)
    }

    public static func hidesBottomTabBarInChat(
        posture: HCDuoWindowPosture, hasActiveSession: Bool, wideWindowConflict: Bool
    ) -> Bool {
        hasActiveSession && (posture == .tallRegular || (posture == .wideRegular && wideWindowConflict))
    }

    /// Allow a 400pt detail beside the sidebar and ten touch rows vertically.
    public static func wideWindowConflict(size: CGSize, previous: Bool = false) -> Bool {
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return false }
        let sidebar = HCShellChromePolicy.sidebarColumnWidth(isiPadOnMac: false, containerWidth: size.width)
        // Require clearance before restoring the bar to avoid flicker during resizing.
        let clearance: CGFloat = previous ? 16 : 0
        return size.width < sidebar.min + 400 + clearance || size.height < 440 + clearance
    }

    /// Container widths below this threshold auto-collapse the leading sidebar when the trailing
    /// Inspector opens, ensuring the main chat reading column never gets squeezed below 400pt.
    public static let inspectorSidebarProtectionWidthThreshold: CGFloat = 1100

    public static func shouldCollapseSidebarForInspector(
        containerWidth: CGFloat,
        isRegularWidth: Bool,
        inspectorPresented: Bool,
        currentVisibility: NavigationSplitViewVisibility
    ) -> Bool {
        guard isRegularWidth,
              inspectorPresented,
              containerWidth.isFinite,
              containerWidth > 0,
              containerWidth < inspectorSidebarProtectionWidthThreshold else {
            return false
        }
        return currentVisibility != .detailOnly
    }

    /// Mirror of `shouldCollapseSidebarForInspector`: when a narrow regular window (< 1100pt)
    /// explicitly re-expands the leading sidebar while the trailing Inspector is open, dismiss
    /// the Inspector so the central chat column never gets squeezed below 400pt.
    public static func shouldDismissInspectorForSidebarExpansion(
        containerWidth: CGFloat,
        isRegularWidth: Bool,
        inspectorPresented: Bool,
        nextVisibility: NavigationSplitViewVisibility
    ) -> Bool {
        guard isRegularWidth,
              inspectorPresented,
              containerWidth.isFinite,
              containerWidth > 0,
              containerWidth < inspectorSidebarProtectionWidthThreshold else {
            return false
        }
        return nextVisibility != .detailOnly
    }

    public static func preferredSplitColumnVisibility(
        posture: HCDuoWindowPosture, hasActiveSession: Bool
    ) -> NavigationSplitViewVisibility {
        switch posture {
        case .compact: .automatic
        case .tallRegular: hasActiveSession ? .detailOnly : .all
        case .wideRegular: .all
        }
    }

    struct SplitContext: Equatable, Sendable {
        let posture: HCDuoWindowPosture
        let selection: HCAdaptiveNavigationPolicy.ChatRouteKey?
    }

    /// A nil recommendation leaves the user's sidebar toggle alone.
    ///
    /// Uses an explicit `hasConfiguredVisibility` flag rather than `current == .automatic` because
    /// `NavigationSplitViewVisibility.automatic` compares equal to `.detailOnly` on iOS.
    static func splitVisibilityUpdate(
        from previous: SplitContext, to next: SplitContext, hasConfiguredVisibility: Bool
    ) -> NavigationSplitViewVisibility? {
        guard next.posture != .compact,
              !hasConfiguredVisibility || previous.posture != next.posture ||
              (next.posture == .tallRegular && previous.selection != next.selection) else { return nil }
        return preferredSplitColumnVisibility(posture: next.posture, hasActiveSession: next.selection != nil)
    }

    // MARK: - Regular / Unfolded Duo Draggable Split Divider

    public static let draggableSidebarWidthRange: ClosedRange<CGFloat> = 220 ... 340
    public static let sidebarCollapseThreshold: CGFloat = 180
    public static let collapsedIconRailWidth: CGFloat = 0

    public enum SidebarDragOutcome: Equatable, Sendable {
        case resize(CGFloat)
        case collapse
    }

    public struct SidebarDragEvaluation: Equatable, Sendable {
        public let previewWidth: CGFloat
        public let showsCollapseIndicator: Bool
        public let commitOutcome: SidebarDragOutcome

        public init(previewWidth: CGFloat, showsCollapseIndicator: Bool, commitOutcome: SidebarDragOutcome) {
            self.previewWidth = previewWidth
            self.showsCollapseIndicator = showsCollapseIndicator
            self.commitOutcome = commitOutcome
        }
    }

    public static func clampedDraggableSidebarWidth(_ width: CGFloat) -> CGFloat {
        guard width.isFinite else { return draggableSidebarWidthRange.lowerBound }
        return min(max(width, draggableSidebarWidthRange.lowerBound), draggableSidebarWidthRange.upperBound)
    }

    public static func resolvedDraggableSidebarWidth(savedWidth: Double?, fallback: CGFloat) -> CGFloat {
        if let savedWidth, savedWidth.isFinite {
            return clampedDraggableSidebarWidth(CGFloat(savedWidth))
        }
        return clampedDraggableSidebarWidth(fallback)
    }

    /// Evaluates an interactive divider drag gesture starting from `startWidth`.
    /// Widths in `220...340pt` resize and persist; dragging below `180pt` displays the `×` collapse
    /// indicator and collapses the sidebar into the narrow icon rail on release.
    public static func evaluateSidebarDrag(
        startWidth: CGFloat,
        translationWidth: CGFloat
    ) -> SidebarDragEvaluation {
        let base = startWidth.isFinite ? startWidth : draggableSidebarWidthRange.lowerBound
        let delta = translationWidth.isFinite ? translationWidth : 0
        let raw = base + delta
        if raw < sidebarCollapseThreshold {
            let preview = max(120, min(raw, sidebarCollapseThreshold))
            return SidebarDragEvaluation(
                previewWidth: preview,
                showsCollapseIndicator: true,
                commitOutcome: .collapse
            )
        }
        let clamped = clampedDraggableSidebarWidth(raw)
        return SidebarDragEvaluation(
            previewWidth: clamped,
            showsCollapseIndicator: false,
            commitOutcome: .resize(clamped)
        )
    }

    /// Resolves the target workspace for creating a new conversation from the collapsed
    /// leading rail, matching `SessionFeedModel.activeTargetWorkspace` so an explicit sidebar scope
    /// always takes precedence over the detail column's open workspace.
    public static func resolvedRailNewSessionWorkspaceJid(
        feedTargetWorkspaceJid: String?,
        sceneSelectedWorkspaceJid: String?,
        storeSelectedWorkspaceJid: String?,
        firstWorkspaceJid: String?
    ) -> String? {
        feedTargetWorkspaceJid ?? sceneSelectedWorkspaceJid ?? storeSelectedWorkspaceJid ?? firstWorkspaceJid
    }

    // MARK: - iPhone Duo Hinge & Book Posture

    /// How the session Inspector is presented inside the regular shell:
    /// - Wide regular windows (`>= 1100pt`, `protectsInspectorSpace == false`, iPad landscape / macOS)
    ///   in flat split view use the trailing `.inspector` column.
    /// - Book Posture AND all `< 1100pt` windows (`protectsInspectorSpace == true`, covering all
    ///   unfolded/book iPhone Duo postures and narrow iPad splits) present the Inspector as an explicit
    ///   `.sheet` overlay and never mount SwiftUI `.inspector(isPresented:)`, preventing spontaneous
    ///   inspector popups during UIKit/Book reparenting (FLP-495 / FLP-553).
    public enum InspectorPresentationMode: Equatable, Sendable {
        case trailingColumn
        case sheetOverlay
    }

    /// Standalone toolbar `ⓘ` inspector button is shown only on regular-width windows without a
    /// vertical system toolbar (iPad / macOS / unfolded portrait), omitting it on iPhone Duo's
    /// vertical edge toolbar and compact widths to prevent right-thumb mistaps while keeping the
    /// `•••` More menu entry and `⌥⌘I` shortcut available everywhere (FLP-553).
    public static func showsStandaloneInspectorToolbarButton(
        hasActiveSession: Bool,
        isRegularWidth: Bool,
        hasVerticalSystemToolbar: Bool
    ) -> Bool {
        hasActiveSession && isRegularWidth && !hasVerticalSystemToolbar
    }

    public static func regularInspectorPresentationMode(
        isBookPosture: Bool,
        protectsInspectorSpace: Bool = false
    ) -> InspectorPresentationMode {
        (isBookPosture || protectsInspectorSpace) ? .sheetOverlay : .trailingColumn
    }

    /// Presents the chat Inspector as a modal `.sheet` strictly while the Chat detail section is
    /// active and the presentation mode resolves to `.sheetOverlay` (Book Posture or `< 1100pt`),
    /// so switching to Agents/Automations never leaks a chat Inspector sheet over another section.
    public static func showsBookInspectorSheet(
        isBookPosture: Bool,
        protectsInspectorSpace: Bool = false,
        activeDetailSection: AppTab,
        inspectorPresented: Bool
    ) -> Bool {
        inspectorPresented
            && regularInspectorPresentationMode(
                isBookPosture: isBookPosture,
                protectsInspectorSpace: protectsInspectorSpace
            ) == .sheetOverlay
            && HCShellChromePolicy.section(for: activeDetailSection) == .chat
    }

    public static func isBookPosture(
        posture: HCDuoWindowPosture,
        hingeState: HCDuoHingeState,
        inspectorPresented: Bool = false,
        protectsInspectorSpace: Bool = true,
        forcedBookOverride: Bool = HCDuoFoldPosturePolicy.isForcedBookModeEnabled()
    ) -> Bool {
        // FLP-495: opening Inspector in Book Posture overlays as a sheet instead of tearing down
        // the 50/50 Book Posture host and destroying `ChatFeatureView`.
        _ = (inspectorPresented, protectsInspectorSpace)
        return HCDuoFoldPosturePolicy.isBookPosture(
            isWideRegular: posture == .wideRegular,
            hingeState: hingeState,
            forcedBookOverride: forcedBookOverride
        )
    }

    /// Opacity (`0...0.45`) for the lightweight hinge fold-transition overlay veil.
    /// Returns strictly `0` when stationary (`blurRadius <= 0.01`) or when `reduceMotion` /
    /// `reduceTransparency` is enabled so no offscreen `.blur(radius:)` layer wraps the root shell (FLP-498).
    public static func foldTransitionVeilOpacity(
        blurRadius: CGFloat,
        reduceMotion: Bool,
        reduceTransparency: Bool
    ) -> Double {
        guard !reduceMotion,
              !reduceTransparency,
              blurRadius.isFinite,
              blurRadius > 0.01 else {
            return 0
        }
        let maxRadius = max(HCDuoFoldPosturePolicy.maxFoldTransitionBlurRadius, 1)
        let normalized = min(max(Double(blurRadius / maxRadius), 0), 1)
        return normalized * 0.45
    }

    public static func foldTransitionBlurRadius(
        hingeState: HCDuoHingeState,
        reduceMotion: Bool,
        reduceTransparency: Bool
    ) -> CGFloat {
        HCDuoFoldPosturePolicy.foldTransitionBlurRadius(
            hingeState: hingeState,
            reduceMotion: reduceMotion,
            reduceTransparency: reduceTransparency
        )
    }

    public static func motionFoldTransitionBlurRadius(
        previous: HCDuoHingeState?,
        current: HCDuoHingeState,
        elapsedSeconds: Double,
        reduceMotion: Bool,
        reduceTransparency: Bool
    ) -> CGFloat {
        HCDuoFoldPosturePolicy.motionFoldTransitionBlurRadius(
            previous: previous,
            current: current,
            elapsedSeconds: elapsedSeconds,
            reduceMotion: reduceMotion,
            reduceTransparency: reduceTransparency
        )
    }

    public static func creaseInsets(
        isBookPosture: Bool,
        containerWidth: CGFloat
    ) -> HCDuoCreaseInsets {
        HCDuoFoldPosturePolicy.creaseInsets(
            isBookPosture: isBookPosture,
            containerWidth: containerWidth
        )
    }
}
