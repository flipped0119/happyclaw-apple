import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// Shared insets of the iOS conversation feed (filter bar, section headers).
enum SessionCardMetrics {
    /// Inset from the list edge.
    static let outerInset: CGFloat = 16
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

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(chips) { filter in
                    chip(filter)
                }
            }
            .padding(.horizontal, SessionCardMetrics.outerInset)
        }
        .accessibilityIdentifier("chat-list-filter-bar")
    }

    private func chip(_ filter: SessionStatusFilter) -> some View {
        let isSelected = filter == selected
        let count = counts[filter]
        return Button {
            HCHaptics.selection()
            onSelect(filter)
        } label: {
            HStack(spacing: 4) {
                Text(filter.title)
                    .font(.footnote.weight(isSelected ? .semibold : .medium))
                if filter != .all, count > 0 {
                    Text("\(count)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(isSelected ? palette.onAccent.opacity(0.85) : palette.textMuted)
                }
            }
            .foregroundStyle(isSelected ? palette.onAccent : palette.textPrimary)
            .padding(.horizontal, 12)
            .frame(minHeight: 30)
            .background(Capsule().fill(isSelected ? palette.accent : palette.groupedCard))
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
