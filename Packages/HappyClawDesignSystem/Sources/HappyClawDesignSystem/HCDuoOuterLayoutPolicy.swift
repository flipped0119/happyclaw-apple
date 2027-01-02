import SwiftUI

/// Pure layout rules for displays where iOS 27.1+ relocates system status/toolbar chrome into a
/// vertical edge column (`hcToolbarVerticalEdge != nil`, such as iPhone Duo's 5.4" 466×678 outer display).
public enum HCDuoOuterLayoutPolicy {
    /// Returns `true` only when the display height is too short for a `.medium` half-sheet
    /// (`verticalSizeClass == .compact`, e.g. landscape phone). Standard iPhones, folded iPhone Duo
    /// (`466×678`), and Duo Split View default to `[.medium, .large]` half-screen sheets with
    /// interactive drag-to-expand (FLP-533).
    public static func usesFullHeightSheet(
        hasVerticalToolbar: Bool,
        isCompactHeight: Bool = false
    ) -> Bool {
        _ = hasVerticalToolbar
        return isCompactHeight
    }

    /// Horizontal insets for chrome stacked above or below a `.listStyle(.insetGrouped)` list
    /// (such as search fields and sheet footers). On a display with a vertical system bar, the
    /// container already carries that edge's safe-area inset, whereas `.insetGrouped` cards extend
    /// right up to the safe-area boundary — omitting the redundant outer padding on the bar edge
    /// keeps both edges flush with the grouped cards.
    public static func insetGroupedAlignedPadding(
        base: CGFloat,
        verticalToolbarEdge: HorizontalEdge?,
        verticalEdgePadding: CGFloat = 0
    ) -> EdgeInsets {
        switch verticalToolbarEdge {
        case .trailing:
            EdgeInsets(top: 0, leading: base, bottom: 0, trailing: verticalEdgePadding)
        case .leading:
            EdgeInsets(top: 0, leading: verticalEdgePadding, bottom: 0, trailing: base)
        case nil:
            EdgeInsets(top: 0, leading: base, bottom: 0, trailing: base)
        }
    }

    /// Maximum width for the centered conversation-list scope title button in the top navigation bar.
    /// When a vertical system toolbar is active, iOS 27 relocates trailing actions (new session / more)
    /// into the side rail, freeing horizontal room in the top bar so workspace names are not needlessly truncated.
    public static func compactScopeTitleMaxWidth(
        listWidth: CGFloat,
        baseMinWidth: CGFloat,
        hasVerticalToolbar: Bool,
        hasInlineInboxButton: Bool
    ) -> CGFloat {
        guard hasVerticalToolbar else {
            return max(baseMinWidth, min(220, listWidth - 260))
        }
        let reservedChrome: CGFloat = hasInlineInboxButton ? 148 : 96
        return max(baseMinWidth, min(240, listWidth - reservedChrome))
    }

    /// Subtle asymmetric compensation for the compact chat composer when a vertical system bar occupies
    /// one edge: gives the opposite outer bezel comfortable corner breathing room (~12pt total with the
    /// 6pt host padding) while staying compact beside the vertical system rail.
    public static func composerVerticalBarCompensation(
        isCompactWidth: Bool,
        verticalToolbarEdge: HorizontalEdge?
    ) -> EdgeInsets {
        guard isCompactWidth else { return EdgeInsets() }
        switch verticalToolbarEdge {
        case .trailing:
            return EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 0)
        case .leading:
            return EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 6)
        case nil:
            return EdgeInsets()
        }
    }

    /// Trailing inset for the compact bottom-right floating glass cluster (`ChatCompactBottomCluster`).
    /// Adds subtle extra breathing room (`16pt`) next to folded iPhone Duo's trailing vertical system
    /// toolbar so the circular orbs never crowd the system rail while keeping `14pt` on standard iPhones (FLP-553).
    public static func compactBottomClusterTrailingPadding(
        verticalToolbarEdge: HorizontalEdge?
    ) -> CGFloat {
        verticalToolbarEdge == .trailing ? 16 : 14
    }

    /// Resolves balanced horizontal padding for a capped-width centered reading/composer column on
    /// regular-width windows with an asymmetric vertical system toolbar (notably iPhone Duo unfolded
    /// landscape `951×669`, where iOS 27's vertical system bar reserves ~84pt on one edge while the
    /// opposite edge has 0pt safe area).
    ///
    /// Shifting the centered column inside the safe area toward the full-window horizontal midpoint—
    /// clamped so at least `minToolbarSidePadding` remains clear of the vertical-toolbar safe edge—
    /// eliminates the ~55pt vs ~140pt lopsided margin while keeping prose, background-work dock,
    /// and the 48pt glass composer on one unified horizontal axis.
    ///
    /// On compact widths (folded Duo outer screen, standard iPhone) or symmetric regular windows
    /// (iPad, Duo portrait, Book Posture), returns symmetric `basePadding`.
    public static func regularColumnHorizontalPadding(
        safeWidth: CGFloat,
        leadingSafeArea: CGFloat,
        trailingSafeArea: CGFloat,
        isRegularWidth: Bool,
        verticalToolbarEdge: HorizontalEdge?,
        columnMaxWidth: CGFloat,
        basePadding: CGFloat,
        minToolbarSidePadding: CGFloat = 16
    ) -> EdgeInsets {
        let symmetric = EdgeInsets(top: 0, leading: basePadding, bottom: 0, trailing: basePadding)
        guard isRegularWidth,
              verticalToolbarEdge != nil,
              safeWidth.isFinite, leadingSafeArea.isFinite, trailingSafeArea.isFinite,
              columnMaxWidth.isFinite, basePadding.isFinite, minToolbarSidePadding.isFinite,
              safeWidth > 0, columnMaxWidth > 0 else {
            return symmetric
        }

        let leadingSafe = max(0, leadingSafeArea)
        let trailingSafe = max(0, trailingSafeArea)
        let asymmetry = trailingSafe - leadingSafe
        guard abs(asymmetry) > 1 else {
            return symmetric
        }

        let effectiveMinSide = max(0, min(basePadding, minToolbarSidePadding))
        let maxShift = max(0, (safeWidth - columnMaxWidth) / 2 - effectiveMinSide)
        guard maxShift > 0.5 else {
            return symmetric
        }

        let desiredShift = abs(asymmetry) / 2
        let appliedShift = min(desiredShift, maxShift)
        // Inside `.frame(maxWidth: columnMaxWidth).padding(insets).frame(maxWidth: .infinity)`,
        // the child shifts by `(padLeading - padTrailing) / 2`, while total padded width must not
        // exceed `safeWidth` (`columnMaxWidth + padLeading + padTrailing <= safeWidth`).
        let slack = max(0, safeWidth - columnMaxWidth)
        let barSidePadding = min(basePadding, max(effectiveMinSide, (slack - 2 * appliedShift) / 2))
        let oppositeSidePadding = barSidePadding + 2 * appliedShift

        if asymmetry > 0 {
            // Vertical toolbar occupies the trailing safe area: shift column right toward screen center.
            return EdgeInsets(top: 0, leading: oppositeSidePadding, bottom: 0, trailing: barSidePadding)
        } else {
            // Vertical toolbar occupies the leading safe area: shift column left toward screen center.
            return EdgeInsets(top: 0, leading: barSidePadding, bottom: 0, trailing: oppositeSidePadding)
        }
    }

    /// Returns the horizontal shift (pt, positive = trailing) applied to a regular centered column
    /// inside its safe-area container by `regularColumnHorizontalPadding`.
    public static func regularColumnHorizontalShift(
        safeWidth: CGFloat,
        leadingSafeArea: CGFloat,
        trailingSafeArea: CGFloat,
        isRegularWidth: Bool,
        verticalToolbarEdge: HorizontalEdge?,
        columnMaxWidth: CGFloat,
        basePadding: CGFloat,
        minToolbarSidePadding: CGFloat = 16
    ) -> CGFloat {
        let insets = regularColumnHorizontalPadding(
            safeWidth: safeWidth,
            leadingSafeArea: leadingSafeArea,
            trailingSafeArea: trailingSafeArea,
            isRegularWidth: isRegularWidth,
            verticalToolbarEdge: verticalToolbarEdge,
            columnMaxWidth: columnMaxWidth,
            basePadding: basePadding,
            minToolbarSidePadding: minToolbarSidePadding
        )
        return (insets.leading - insets.trailing) / 2
    }
}
