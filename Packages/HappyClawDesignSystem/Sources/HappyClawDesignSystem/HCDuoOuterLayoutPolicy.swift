import SwiftUI

/// Pure layout rules for displays where iOS 27.1+ relocates system status/toolbar chrome into a
/// vertical edge column (`hcToolbarVerticalEdge != nil`, such as iPhone Duo's 5.4" 466×678 outer display).
public enum HCDuoOuterLayoutPolicy {
    /// On a compact-height display with a vertical system toolbar, `.medium` sheets are ~340pt tall
    /// and leave a trailing safe-area mismatch between the sheet navigation bar and inset-grouped lists.
    /// Presenting at `.large` lets iOS 27 align the bar flush with the content column and dock
    /// secondary toolbar items cleanly into the vertical system rail.
    public static func usesFullHeightSheet(hasVerticalToolbar: Bool) -> Bool {
        hasVerticalToolbar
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
}
