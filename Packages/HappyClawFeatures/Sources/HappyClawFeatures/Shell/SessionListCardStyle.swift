import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens

/// Shared insets of the iOS conversation feed (filter bar, section headers).
enum SessionCardMetrics {
    /// Inset from the list edge.
    static let outerInset: CGFloat = 16
    /// Gap between grouped cards.
    static let sectionSpacing: CGFloat = 20
    /// Widest a card gets on iPad / large windows.
    static let maxCardWidth: CGFloat = 720

    /// Extra horizontal content margin that keeps cards at most `maxCardWidth` wide.
    static func extraSideMargin(forListWidth width: CGFloat) -> CGFloat {
        max(0, (width - maxCardWidth - outerInset * 2) / 2)
    }

    /// Full horizontal content margin of the card list: the card inset plus the width cap.
    /// (A zero `contentMargins` would put the cards flush against the screen edges.)
    static func sideMargin(forListWidth width: CGFloat) -> CGFloat {
        outerInset + extraSideMargin(forListWidth: width)
    }
}

/// Plain section title (置顶 / 今天 / …): small secondary text on the canvas, no band and no
/// count pill, so it reads as a quiet divider between groups of rows.
struct SessionCardSectionHeader: View {
    let title: String
    let palette: HappyClawPalette

    var body: some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(palette.textSecondary)
            .textCase(nil)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 14)
            .padding(.bottom, 2)
    }
}

/// Gestalt proximity & subtle semantic differentiation rules for expanded sidebar drawer section
/// headers (`等你回复 / 置顶 / 今天 / 昨天 / 更早 / 自动流水线`, FLP-533):
/// - Non-first sections get `14pt` breathing space + a delicate `0.5pt` top hairline, while staying
///   tightly grouped (`4pt`) above their own first row.
/// - `.needsYou` surfaces a subtle leading warning dot, crisp `textPrimary` weight, and trailing count.
/// - `.pinned` displays a compact `10pt` `pin.fill` glyph in `textSecondary`.
/// - Time & pipeline headers use clear `textSecondary` `.caption.weight(.semibold)` with subtle tracking.
enum HCSidebarSectionHeaderStylePolicy {
    static let firstTopSpacing: CGFloat = 6
    static let subsequentTopSpacing: CGFloat = 14
    static let bottomSpacing: CGFloat = 4
    static let hairlineOpacity: Double = 0.32
    static let titleTracking: CGFloat = 0.3

    static func topSpacing(isFirst: Bool) -> CGFloat {
        isFirst ? firstTopSpacing : subsequentTopSpacing
    }

    static func showsTopHairline(isFirst: Bool) -> Bool {
        !isFirst
    }

    static func showsWaitingDot(for bucket: SessionFeedGrouping.Bucket) -> Bool {
        bucket == .needsYou
    }

    static func showsPinGlyph(for bucket: SessionFeedGrouping.Bucket) -> Bool {
        bucket == .pinned
    }

    static func showsTrailingCount(for bucket: SessionFeedGrouping.Bucket) -> Bool {
        bucket == .needsYou
    }
}

/// Differentiated, Apple-restrained section header rendered inside the floating sidebar drawer.
struct SidebarSectionHeaderView: View {
    let section: SessionFeedRenderedSection
    let isFirst: Bool
    let palette: HappyClawPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if HCSidebarSectionHeaderStylePolicy.showsTopHairline(isFirst: isFirst) {
                Rectangle()
                    .fill(palette.border.opacity(HCSidebarSectionHeaderStylePolicy.hairlineOpacity))
                    .frame(height: 0.5)
                    .padding(.bottom, 10)
                    .accessibilityHidden(true)
            }
            HStack(alignment: .center, spacing: 5) {
                if HCSidebarSectionHeaderStylePolicy.showsWaitingDot(for: section.bucket) {
                    Circle()
                        .fill(palette.warning.opacity(0.85))
                        .frame(width: 5.5, height: 5.5)
                        .accessibilityHidden(true)
                } else if HCSidebarSectionHeaderStylePolicy.showsPinGlyph(for: section.bucket) {
                    Image(systemName: "pin.fill")
                        .hcScaledFont(size: 10, weight: .medium)
                        .foregroundStyle(palette.textSecondary)
                        .accessibilityHidden(true)
                }
                Text(section.title)
                    .font(.caption.weight(.semibold))
                    .tracking(HCSidebarSectionHeaderStylePolicy.titleTracking)
                    .foregroundStyle(
                        section.bucket == .needsYou ? palette.textPrimary : palette.textSecondary
                    )
                    .textCase(nil)
                Spacer(minLength: 4)
                if HCSidebarSectionHeaderStylePolicy.showsTrailingCount(for: section.bucket),
                   section.rowCount > 0 {
                    Text("\(section.rowCount)")
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(palette.textMuted)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, HCSidebarSectionHeaderStylePolicy.topSpacing(isFirst: isFirst))
        .padding(.bottom, HCSidebarSectionHeaderStylePolicy.bottomSpacing)
    }
}

/// Compact status chips: 全部 plus only the statuses that currently have rows (see
/// `SessionStatusFilter.visibleChips`). Hidden entirely when every row is idle.
struct SessionStatusFilterBar: View {
    let chips: [SessionStatusFilter]
    let selected: SessionStatusFilter
    let counts: SessionStatusCounts
    let palette: HappyClawPalette
    let onSelect: (SessionStatusFilter) -> Void
    @ScaledMetric(relativeTo: .footnote) private var dotSize: CGFloat = 6

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(chips) { filter in
                    chip(filter)
                }
            }
        }
        .scrollIndicators(.hidden)
        // The list's horizontal content margin (SessionCardMetrics.sideMargin) lines this up with the cards.
        .accessibilityIdentifier("chat-list-filter-bar")
    }

    /// Dot colour for a chip; 全部 uses the accent.
    static func dotStatus(_ filter: SessionStatusFilter) -> HappyClawRunStatus? {
        switch filter {
        case .all: return nil
        case .running: return .running
        case .waiting: return .waiting
        case .failed: return .failed
        case .unreadDone: return .done
        }
    }

    static func selectedChipFill(isDark: Bool) -> Color {
        isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.07)
    }

    private func dotColor(_ filter: SessionStatusFilter) -> Color {
        Self.dotStatus(filter).map { palette.status($0) } ?? palette.accent
    }

    private func chip(_ filter: SessionStatusFilter) -> some View {
        let isSelected = filter == selected
        let count = counts[filter]
        return Button {
            HCHaptics.selection()
            onSelect(filter)
        } label: {
            HStack(spacing: 5) {
                if filter != .all {
                    Circle()
                        .fill(dotColor(filter).opacity(0.85))
                        .frame(width: dotSize, height: dotSize)
                }
                Text(filter.title)
                    .font(.footnote.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                Text("\(count)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(isSelected ? palette.textSecondary : palette.textMuted)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background {
                if isSelected {
                    Capsule()
                        .fill(Self.selectedChipFill(isDark: palette.isDark))
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier(filter.accessibilityId)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Small count badge pinned to a toolbar icon's corner (the inbox), like a tab-bar badge
/// instead of a capsule next to the icon.
struct HCToolbarBadge: View {
    let count: Int
    let palette: HappyClawPalette

    static func text(for count: Int) -> String? {
        PendingInbox.badgeText(for: count)
    }

    var body: some View {
        if let text = Self.text(for: count) {
            Text(text)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(palette.onAccent)
                .padding(.horizontal, 4)
                .frame(minWidth: 17, minHeight: 17)
                .background(Capsule().fill(palette.accent))
                .fixedSize()
                .accessibilityHidden(true)
        }
    }
}
