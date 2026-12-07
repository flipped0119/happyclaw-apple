import SwiftUI
import WidgetKit
import ActivityKit
import HappyClawCore

// MARK: - Dynamic Island Compact / Minimal Primitives (Adapted from nwverse/persona, MIT)

/// Reads iOS 27's `isDynamicIslandLimitedInWidth` when built with Swift 6.4+ SDKs; safely defaults to `false` on iOS 26.
struct HCIslandWidth<Content: View>: View {
    let content: (Bool) -> Content

    init(@ViewBuilder content: @escaping (Bool) -> Content) {
        self.content = content
    }

    var body: some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            HCIslandWidthIOS27(content: content)
        } else {
            content(false)
        }
        #else
        content(false)
        #endif
    }
}

#if compiler(>=6.4)
@available(iOS 27.0, *)
private struct HCIslandWidthIOS27<Content: View>: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    let content: (Bool) -> Content

    var body: some View {
        content(limited)
    }
}
#endif

/// Bold rounded integer capped at `99+`, never wraps or shrinks awkwardly inside the island.
struct HCIslandNumber: View {
    let count: Int
    let color: Color
    var small: Bool = false

    private var label: String {
        count > 99 ? HCFleetText.many : "\(count)"
    }

    var body: some View {
        Text(label)
            .font(HCIslandMetrics.numberFont(small: small))
            .monospacedDigit()
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
    }
}

/// Crisp status icon + colored count (or solid green dot + green count for `.done`).
struct HCIslandPair: View {
    let symbol: String
    let count: Int
    let color: Color
    var isDot: Bool = false
    var small: Bool = false

    var body: some View {
        HStack(spacing: small ? HCIslandMetrics.smallGap : HCIslandMetrics.gap) {
            if isDot {
                let d = small ? HCIslandMetrics.smallDot : HCIslandMetrics.dot
                Circle()
                    .fill(color)
                    .frame(width: d, height: d)
            } else {
                Image(systemName: symbol)
                    .font(HCIslandMetrics.symbolFont(small: small))
                    .foregroundStyle(color)
            }
            HCIslandNumber(count: count, color: color, small: small)
        }
        .fixedSize()
    }
}

/// Ring fallback used when `isDynamicIslandLimitedInWidth` is active and count has 2 digits (`10...99`).
struct HCIslandRing: View {
    let count: Int
    let color: Color

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(color, lineWidth: HCIslandMetrics.ring)
            HCIslandNumber(count: count, color: color, small: true)
        }
        .frame(width: HCIslandMetrics.limitedContent, height: HCIslandMetrics.limitedContent)
    }
}

/// Renders one `HCIslandCell` in compact or minimal styling.
struct HCIslandCellView: View {
    let cell: HCIslandCell
    var small: Bool = false

    var body: some View {
        switch cell {
        case let .needsYou(n):
            HCIslandPair(
                symbol: HCFleetSymbol.needsYou,
                count: n,
                color: HCFleetPalette.needsYou.dot(onDark: true),
                small: small
            )
        case let .working(n):
            HCIslandPair(
                symbol: HCFleetSymbol.working,
                count: n,
                color: HCFleetPalette.working.dot(onDark: true),
                small: small
            )
        case let .failed(n):
            HCIslandPair(
                symbol: HCFleetSymbol.failed,
                count: n,
                color: HCFleetPalette.failed.dot(onDark: true),
                small: small
            )
        case let .done(n):
            HCIslandPair(
                symbol: HCFleetSymbol.done,
                count: n,
                color: HCFleetPalette.done.dot(onDark: true),
                isDot: true,
                small: small
            )
        case let .timer(since):
            HCCompactElapsedTimer(since: since)
        case .empty:
            EmptyView()
        }
    }
}

/// Compact trailing elapsed timer shown when only 1 active working category exists.
struct HCCompactElapsedTimer: View {
    let since: Date

    private var safeStart: Date {
        min(since, Date())
    }

    var body: some View {
        HStack(spacing: HCIslandMetrics.gap) {
            Image(systemName: HCFleetSymbol.timer)
                .font(.system(size: HCIslandMetrics.timerSymbol, weight: .bold))
                .foregroundStyle(HCFleetPalette.working.dot(onDark: true))
            Text(timerInterval: safeStart...Date.distantFuture, countsDown: false, showsHours: false)
                .font(.system(size: HCIslandMetrics.timerNumber, weight: .semibold).monospacedDigit())
                .foregroundStyle(HCFleetPalette.working.text(onDark: true))
                .lineLimit(1)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: HCIslandMetrics.timerWidth, alignment: .trailing)
        }
    }
}

/// Width-aware minimal / narrow-island glyph (`HCIslandGlyphLook`: pair / 24pt ring / "99+").
struct HCIslandGlyph: View {
    let cell: HCIslandCell
    let limited: Bool

    var body: some View {
        if let count = cell.count, let color = color(for: cell) {
            switch HCIslandGlyphLook.resolve(count: count, limited: limited) {
            case .pair:
                HCIslandCellView(cell: cell, small: true)
            case .ring:
                HCIslandRing(count: count, color: color)
            case .many:
                Text(HCFleetText.many)
                    .font(HCIslandMetrics.numberFont(small: true))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .fixedSize()
            }
        } else if case .timer = cell, limited {
            Image(systemName: HCFleetSymbol.timer)
                .font(HCIslandMetrics.symbolFont(small: true))
                .foregroundStyle(HCFleetPalette.working.dot(onDark: true))
                .frame(width: HCIslandMetrics.limitedContent, height: HCIslandMetrics.limitedContent)
        } else {
            HCIslandCellView(cell: cell, small: true)
        }
    }

    private func color(for cell: HCIslandCell) -> Color? {
        switch cell {
        case .needsYou: return HCFleetPalette.needsYou.dot(onDark: true)
        case .working: return HCFleetPalette.working.dot(onDark: true)
        case .failed: return HCFleetPalette.failed.dot(onDark: true)
        case .done: return HCFleetPalette.done.dot(onDark: true)
        case .timer, .empty: return nil
        }
    }
}

/// Compact leading side: `[22pt circular avatar] [bare colored count]` (matches Persona compact screenshot).
struct HCIslandLeading: View {
    let state: HCFleetState
    let cell: HCIslandCell
    let isStale: Bool

    private var mood: HCFleetAvatarMood {
        HCFleetAvatarMood.resolve(phase: state.phase, isStale: isStale)
    }

    var body: some View {
        HCIslandWidth { limited in
            HStack(spacing: HCIslandMetrics.faceGap) {
                HCFleetAvatarFace(
                    look: state.avatarLook,
                    mood: mood,
                    size: HCIslandMetrics.face
                )
                if !limited {
                    leadingCount
                }
            }
            .padding(.leading, HCIslandMetrics.edge)
            .frame(maxWidth: limited ? HCIslandMetrics.limitedContent : HCIslandMetrics.compactContent, alignment: .leading)
        }
    }

    @ViewBuilder
    private var leadingCount: some View {
        switch cell {
        case let .needsYou(n):
            HCIslandNumber(count: n, color: HCFleetPalette.needsYou.dot(onDark: true))
        case let .working(n):
            HCIslandNumber(count: n, color: HCFleetPalette.working.dot(onDark: true))
        case let .failed(n):
            HCIslandNumber(count: n, color: HCFleetPalette.failed.dot(onDark: true))
        case .done, .timer:
            HCIslandCellView(cell: cell)
        case .empty:
            EmptyView()
        }
    }
}

/// Compact trailing side: secondary status pair (e.g. green `● 2`), elapsed timer, or width-limited glyph.
/// When iOS 27 reports `isDynamicIslandLimitedInWidth`, leading hides its count to fit the avatar in 24 pt,
/// so trailing elevates to `HCIslandCell.compactTrailing(for: state, limited: true)` (`minimal(state)`),
/// keeping the single highest-urgency count visible and avoiding timer overflow.
struct HCIslandTrailing: View {
    let state: HCFleetState

    var body: some View {
        HCIslandWidth { limited in
            let resolved = HCIslandCell.compactTrailing(for: state, limited: limited)
            Group {
                if limited {
                    HCIslandGlyph(cell: resolved, limited: true)
                } else {
                    HCIslandCellView(cell: resolved, small: false)
                }
            }
            .padding(.trailing, HCIslandMetrics.edge)
            .frame(maxWidth: limited ? HCIslandMetrics.limitedContent : HCIslandMetrics.compactContent, alignment: .trailing)
        }
    }
}

/// Minimal Dynamic Island pill (when another Live Activity shares the island).
struct HCIslandMinimal: View {
    let state: HCFleetState
    let isStale: Bool

    private var cell: HCIslandCell {
        HCIslandCell.minimal(state)
    }

    private var mood: HCFleetAvatarMood {
        HCFleetAvatarMood.resolve(phase: state.phase, isStale: isStale)
    }

    var body: some View {
        HCIslandWidth { limited in
            if cell == .empty {
                HCFleetAvatarFace(
                    look: state.avatarLook,
                    mood: mood,
                    size: HCIslandMetrics.limitedContent
                )
            } else {
                HCIslandGlyph(cell: cell, limited: limited)
                    .frame(maxWidth: limited ? HCIslandMetrics.limitedContent : HCIslandMetrics.minimalContent)
            }
        }
    }
}

// MARK: - Expanded Dynamic Island & Lock Screen Rows

/// Horizontal summary chips shown in Expanded top-right (`⚙ 2  ● 2`) and Lock Screen header.
struct HCFleetCounts: View {
    let state: HCFleetState
    let onDark: Bool
    var verbose: Bool = false

    private var cells: [HCIslandCell] {
        HCIslandCell.countCells(for: state)
    }

    var body: some View {
        if cells.isEmpty {
            Text("全部完成")
                .font(.caption.weight(.semibold))
                .foregroundStyle(onDark ? Color.white.opacity(0.6) : .secondary)
                .lineLimit(1)
        } else {
            HStack(spacing: 10) {
                ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                    chip(for: cell)
                }
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    private func chip(for cell: HCIslandCell) -> some View {
        switch cell {
        case let .needsYou(n):
            chipBody(
                symbol: HCFleetSymbol.needsYou,
                text: verbose ? HCFleetText.countLabel(.needsYou, count: n) : (n > 99 ? HCFleetText.many : "\(n)"),
                color: HCFleetPalette.needsYou.dot(onDark: onDark),
                isDot: false
            )
        case let .working(n):
            chipBody(
                symbol: HCFleetSymbol.working,
                text: verbose ? HCFleetText.countLabel(.working, count: n) : (n > 99 ? HCFleetText.many : "\(n)"),
                color: HCFleetPalette.working.dot(onDark: onDark),
                isDot: false
            )
        case let .failed(n):
            chipBody(
                symbol: HCFleetSymbol.failed,
                text: verbose ? HCFleetText.countLabel(.failed, count: n) : (n > 99 ? HCFleetText.many : "\(n)"),
                color: HCFleetPalette.failed.dot(onDark: onDark),
                isDot: false
            )
        case let .done(n):
            chipBody(
                symbol: HCFleetSymbol.done,
                text: verbose ? HCFleetText.countLabel(.done, count: n) : (n > 99 ? HCFleetText.many : "\(n)"),
                color: HCFleetPalette.done.dot(onDark: onDark),
                isDot: true
            )
        case .timer, .empty:
            EmptyView()
        }
    }

    private func chipBody(symbol: String, text: String, color: Color, isDot: Bool) -> some View {
        HStack(spacing: 4) {
            if isDot {
                Circle()
                    .fill(color)
                    .frame(width: HCIslandMetrics.dot, height: HCIslandMetrics.dot)
            } else {
                Image(systemName: symbol)
                    .font(HCIslandMetrics.symbolFont(small: false))
                    .foregroundStyle(color)
            }
            Text(text)
                .font(verbose ? .caption.weight(.semibold) : HCIslandMetrics.numberFont(small: false))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .fixedSize()
    }
}

/// Custom 48×4pt static Capsule progress bar (never system `ProgressView`, matching Persona).
struct HCFleetProgressBar: View {
    let fraction: Double
    let tint: Color
    let onDark: Bool

    private var clamped: Double {
        min(max(fraction, 0), 1)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(HCFleetPalette.track(onDark: onDark))
                .frame(width: HCIslandMetrics.bar, height: HCIslandMetrics.barHeight)
            Capsule()
                .fill(tint)
                .frame(width: max(HCIslandMetrics.barHeight, HCIslandMetrics.bar * clamped), height: HCIslandMetrics.barHeight)
        }
        .frame(width: HCIslandMetrics.bar, height: HCIslandMetrics.barHeight, alignment: .leading)
    }
}

/// Right-aligned live elapsed timer for expanded Dynamic Island and Lock Screen rows (`0:02:13` amber).
struct HCFleetRowTimer: View {
    let since: Date
    let onDark: Bool

    private var safeStart: Date {
        min(since, Date())
    }

    var body: some View {
        Text(timerInterval: safeStart...Date.distantFuture, countsDown: false)
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(HCFleetPalette.working.text(onDark: onDark))
            .lineLimit(1)
            .multilineTextAlignment(.trailing)
            .frame(maxWidth: HCIslandMetrics.expandedTimerWidth, alignment: .trailing)
    }
}

/// One clickable session/work-item row inside the expanded Dynamic Island or Lock Screen card.
struct HCFleetRow: View {
    let item: HCFleetItem
    let onDark: Bool

    private var dotColor: Color {
        HCFleetPalette.dot(for: item.kind, onDark: onDark)
    }

    private var titleColor: Color {
        onDark ? .white : .primary
    }

    private var mutedColor: Color {
        onDark ? Color.white.opacity(0.65) : .secondary
    }

    var body: some View {
        Link(destination: item.deepLinkURL) {
            Group {
                if item.kind == .working && (item.isBackground || item.progress != nil) {
                    backgroundOrProgressRow
                } else {
                    standardRow
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var statusDot: some View {
        Circle()
            .fill(dotColor)
            .frame(width: HCIslandMetrics.rowDot, height: HCIslandMetrics.rowDot)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
    }

    private var standardRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            statusDot

            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !item.place.isEmpty {
                        Text(item.place)
                            .font(.caption2)
                            .foregroundStyle(mutedColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(-1)
                    }
                }

                if item.kind.isNeedsYou || item.kind == .failed {
                    Text(HCFleetText.detailLine(item))
                        .font(.caption)
                        .foregroundStyle(item.kind == .failed ? HCFleetPalette.failed.text(onDark: onDark) : mutedColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 4)

            trailingBadge
        }
    }

    /// Background / multi-step Todo row: line 1 shows title + tag/place + clock;
    /// line 2 (indented 15 pt under the title) shows detail + right-aligned 48×4 pt progress bar.
    private var backgroundOrProgressRow: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                statusDot
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    let tag = item.isBackground ? HCFleetText.backgroundTag : item.place
                    if !tag.isEmpty {
                        Text(tag)
                            .font(.caption2)
                            .foregroundStyle(mutedColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(-1)
                    }
                }
                Spacer(minLength: 4)
                trailingBadge
            }

            HStack(spacing: 8) {
                Text(HCFleetText.detailLine(item))
                    .font(.caption)
                    .foregroundStyle(mutedColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let fraction = item.progress?.fraction {
                    HCFleetProgressBar(
                        fraction: fraction,
                        tint: HCFleetPalette.working.dot(onDark: onDark),
                        onDark: onDark
                    )
                }
            }
            .padding(.leading, HCIslandMetrics.rowInset)
        }
    }

    @ViewBuilder
    private var trailingBadge: some View {
        switch item.kind {
        case .working:
            if let since = item.sinceDate {
                HCFleetRowTimer(since: since, onDark: onDark)
            }
        case .question:
            Text("待回答")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(HCFleetPalette.needsYou.text(onDark: onDark))
                .lineLimit(1)
                .fixedSize()
        case .approval:
            Text("待批准")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(HCFleetPalette.needsYou.text(onDark: onDark))
                .lineLimit(1)
                .fixedSize()
        case .failed:
            Text("失败")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(HCFleetPalette.failed.text(onDark: onDark))
                .lineLimit(1)
                .fixedSize()
        case .done:
            Text("完成")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(HCFleetPalette.done.text(onDark: onDark))
                .lineLimit(1)
                .fixedSize()
        }
    }
}

/// Expanded Dynamic Island bottom region (up to 2 clickable rows + `+N 个` overflow + optional stale notice).
struct HCIslandExpandedBottom: View {
    let state: HCFleetState
    let isStale: Bool

    private let maxVisibleRows = 2

    var body: some View {
        let visibleItems = Array(state.items.prefix(maxVisibleRows))
        let hidden = state.hiddenCount(showing: maxVisibleRows)
        let rowSpacing = state.isIslandPacked(showing: maxVisibleRows)
            ? HCIslandMetrics.packedRowGap
            : HCIslandMetrics.rowGap

        VStack(alignment: .leading, spacing: rowSpacing) {
            if visibleItems.isEmpty {
                Text(HCFleetText.headline(state))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .padding(.leading, HCIslandMetrics.rowInset)
            } else {
                ForEach(visibleItems) { item in
                    HCFleetRow(item: item, onDark: true)
                }
            }

            if hidden > 0 {
                Text(HCFleetText.more(hidden))
                    .font(.caption)
                    .foregroundStyle(Color.white.opacity(0.55))
                    .padding(.leading, HCIslandMetrics.rowInset)
            }

            if isStale {
                HStack(spacing: 4) {
                    Image(systemName: HCFleetSymbol.stale)
                    Text(HCFleetText.staleBanner)
                }
                .font(.caption2)
                .foregroundStyle(Color.white.opacity(0.55))
                .padding(.leading, HCIslandMetrics.rowInset)
            }
        }
        .padding(.top, HCIslandMetrics.rowsTop)
        .padding(.horizontal, 6)
    }
}

// MARK: - Lock Screen Card & Apple Watch Smart Stack (.small)

struct HCFleetLockScreen: View {
    @Environment(\.activityFamily) private var activityFamily
    let state: HCFleetState
    let isStale: Bool

    private var mood: HCFleetAvatarMood {
        HCFleetAvatarMood.resolve(phase: state.phase, isStale: isStale)
    }

    var body: some View {
        if activityFamily == .small {
            watchCompactCard
        } else {
            phoneLockScreenCard
        }
    }

    private var phoneLockScreenCard: some View {
        let maxVisibleRows = state.lockScreenMaxVisibleRows(isStale: isStale)
        let visibleItems = Array(state.items.prefix(maxVisibleRows))
        let hidden = state.hiddenCount(showing: maxVisibleRows)
        let isPacked = state.isIslandPacked(showing: maxVisibleRows) || isStale

        return VStack(alignment: .leading, spacing: isPacked ? 6 : 8) {
            HStack(spacing: 10) {
                HCFleetAvatarFace(
                    look: state.avatarLook,
                    mood: mood,
                    size: HCIslandMetrics.lockFace
                )

                Text("HappyClaw")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer(minLength: 6)

                ViewThatFits(in: .horizontal) {
                    HCFleetCounts(state: state, onDark: true, verbose: true)
                    HCFleetCounts(state: state, onDark: true, verbose: false)
                }
            }

            if !visibleItems.isEmpty {
                VStack(alignment: .leading, spacing: isPacked ? HCIslandMetrics.packedRowGap : 6) {
                    ForEach(visibleItems) { item in
                        HCFleetRow(item: item, onDark: true)
                    }
                    if hidden > 0 {
                        Text(HCFleetText.more(hidden))
                            .font(.caption)
                            .foregroundStyle(Color.white.opacity(0.55))
                            .padding(.leading, HCIslandMetrics.rowInset)
                    }
                }
            } else {
                Text(HCFleetText.headline(state))
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.72))
            }

            if isStale {
                HStack(spacing: 4) {
                    Image(systemName: HCFleetSymbol.stale)
                    Text(HCFleetText.staleBanner)
                }
                .font(.caption2)
                .foregroundStyle(Color.white.opacity(0.58))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .dynamicTypeSize(...DynamicTypeSize.large)
        .widgetURL(state.wholeDeepLinkURL)
    }

    private var watchCompactCard: some View {
        HStack(spacing: 8) {
            HCFleetAvatarFace(
                look: state.avatarLook,
                mood: mood,
                size: 24
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(HCFleetText.headline(state))
                    .font(.caption.weight(.bold))
                    .foregroundStyle(HCFleetPalette.tint(for: state.phase, onDark: true))
                    .lineLimit(1)
                if let first = state.items.first {
                    Text(first.title)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .environment(\.colorScheme, .dark)
        .widgetURL(state.wholeDeepLinkURL)
    }
}
