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

/// Compact status chips: 全部 plus only the statuses that currently have rows (see
/// `SessionStatusFilter.visibleChips`). Hidden entirely when every row is idle.
struct SessionStatusFilterBar: View {
    let chips: [SessionStatusFilter]
    let selected: SessionStatusFilter
    let counts: SessionStatusCounts
    let palette: HappyClawPalette
    let onSelect: (SessionStatusFilter) -> Void
    @ScaledMetric(relativeTo: .footnote) private var dotSize: CGFloat = 7

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(chips) { filter in
                    chip(filter)
                }
            }
            .padding(.horizontal, 6)
        }
        .background(palette.groupedCard)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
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

    private func dotColor(_ filter: SessionStatusFilter) -> Color {
        Self.dotStatus(filter).map { palette.status($0) } ?? palette.accent
    }

    private func selectedFill(_ filter: SessionStatusFilter) -> Color {
        Self.dotStatus(filter).map { palette.statusSoft($0) } ?? palette.accentSoft
    }

    private func chip(_ filter: SessionStatusFilter) -> some View {
        let isSelected = filter == selected
        let count = counts[filter]
        return Button {
            HCHaptics.selection()
            onSelect(filter)
        } label: {
            HStack(spacing: 6) {
                Circle().fill(dotColor(filter)).frame(width: dotSize, height: dotSize)
                Text(filter.title)
                    .font(.footnote.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(palette.textPrimary)
                Text("\(count)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(palette.textMuted)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(Capsule().fill(isSelected ? selectedFill(filter) : Color.clear))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
        guard count > 0 else { return nil }
        return count > 99 ? "99+" : "\(count)"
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
