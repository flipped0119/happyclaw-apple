import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

/// Where a row sits inside its section card; decides which corners are rounded.
enum SessionCardPosition: Equatable, Sendable {
    case only, first, middle, last

    init(index: Int, count: Int) {
        switch (index, count) {
        case (_, ...1): self = .only
        case (0, _): self = .first
        case (count - 1, _): self = .last
        default: self = .middle
        }
    }

    var topRadius: CGFloat { self == .only || self == .first ? SessionCardMetrics.radius : 0 }
    var bottomRadius: CGFloat { self == .only || self == .last ? SessionCardMetrics.radius : 0 }
    var showsSeparator: Bool { self == .first || self == .middle }
}

enum SessionCardMetrics {
    static let radius: CGFloat = 18
    /// Card inset from the list edge; row content is indented by this plus `contentInset`.
    static let outerInset: CGFloat = 16
    static let contentInset: CGFloat = 14
}

/// Row background that draws one slice of a rounded section card on the grouped page colour.
/// The feed keeps a plain `List` (shared with directory mode), so cards are composed per row.
struct SessionCardRowBackground: View {
    let position: SessionCardPosition
    let fill: Color
    let palette: HappyClawPalette

    var body: some View {
        ZStack(alignment: .bottom) {
            palette.groupedBackground
            UnevenRoundedRectangle(
                topLeadingRadius: position.topRadius,
                bottomLeadingRadius: position.bottomRadius,
                bottomTrailingRadius: position.bottomRadius,
                topTrailingRadius: position.topRadius,
                style: .continuous
            )
            .fill(fill)
            .padding(.horizontal, SessionCardMetrics.outerInset)
            if position.showsSeparator {
                Rectangle()
                    .fill(palette.border.opacity(0.5))
                    .frame(height: 0.5)
                    .padding(.leading, SessionCardMetrics.outerInset + SessionCardMetrics.contentInset + 25)
                    .padding(.trailing, SessionCardMetrics.outerInset + SessionCardMetrics.contentInset)
            }
        }
    }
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
                HStack(spacing: 8) {
                    ForEach(SessionStatusFilter.allCases) { filter in
                        chip(filter)
                    }
                }
                .padding(.horizontal, SessionCardMetrics.outerInset)
                .padding(.vertical, 2)
            }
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
            .padding(.horizontal, 12)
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

extension View {
    /// List-row traits for the iOS card feed. Applied outside `.equatable()`: `EquatableView`
    /// hides row traits (background, separator) from the enclosing `List`.
    @ViewBuilder
    func sessionCardRowChrome(
        position: SessionCardPosition?,
        isSelected: Bool,
        verticalInset: CGFloat = 11,
        palette: HappyClawPalette
    ) -> some View {
        if let position {
            let inset = SessionCardMetrics.outerInset + SessionCardMetrics.contentInset
            self
                .listRowInsets(EdgeInsets(top: verticalInset, leading: inset, bottom: verticalInset, trailing: inset))
                .listRowSeparator(.hidden)
                .listRowBackground(
                    SessionCardRowBackground(
                        position: position,
                        fill: isSelected ? palette.accentSoft.opacity(0.45) : palette.groupedCard,
                        palette: palette
                    )
                )
        } else {
            self
        }
    }
}
