import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// Shared insets of the iOS conversation feed (filter bar, section headers).
enum SessionCardMetrics {
    /// Inset from the list edge.
    static let outerInset: CGFloat = 16
}

/// Section title outside the card: gray medium text with an optional count badge.
struct SessionCardSectionHeader: View {
    let title: String
    let count: Int?
    let palette: HappyClawPalette

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(palette.textSecondary)
            if let count {
                Text("\(count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(palette.groupedCard))
            }
            Spacer(minLength: 0)
        }
        .textCase(nil)
        .padding(.leading, SessionCardMetrics.outerInset + 4 - 16)
        .padding(.top, 6)
    }
}

/// Horizontally scrolling status chips with counts, plus a filter menu on the right.
struct SessionStatusFilterBar: View {
    let selected: SessionStatusFilter
    let counts: SessionStatusCounts
    let palette: HappyClawPalette
    let onSelect: (SessionStatusFilter) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(SessionStatusFilter.allCases) { filter in
                        chip(filter)
                    }
                }
                .padding(.horizontal, SessionCardMetrics.outerInset)
                .padding(.vertical, 2)
            }
            .mask(
                LinearGradient(
                    stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.9), .init(color: .clear, location: 1)],
                    startPoint: .leading, endPoint: .trailing
                )
            )
            Menu {
                Picker("筛选", selection: Binding(get: { selected }, set: { onSelect($0) })) {
                    ForEach(SessionStatusFilter.allCases) { filter in
                        Text("\(filter.title)（\(counts[filter])）").tag(filter)
                    }
                }
            } label: {
                Image(systemName: selected == .all
                      ? "line.3.horizontal.decrease.circle"
                      : "line.3.horizontal.decrease.circle.fill")
                    .font(.title3)
                    .foregroundStyle(selected == .all ? palette.textSecondary : palette.accent)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("筛选")
            .accessibilityIdentifier("chat-list-filter-menu")
            .padding(.trailing, SessionCardMetrics.outerInset - 8)
        }
    }

    private func chip(_ filter: SessionStatusFilter) -> some View {
        let isSelected = filter == selected
        return Button {
            HCHaptics.selection()
            onSelect(filter)
        } label: {
            HStack(spacing: 4) {
                Text(filter.title)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                Text("\(counts[filter])")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(isSelected ? palette.onAccent.opacity(0.85) : palette.textMuted)
            }
            .foregroundStyle(isSelected ? palette.onAccent : palette.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Capsule().fill(isSelected ? palette.accent : palette.groupedCard))
            .overlay(Capsule().strokeBorder(palette.border.opacity(isSelected ? 0 : 0.6), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(filter.accessibilityId)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
