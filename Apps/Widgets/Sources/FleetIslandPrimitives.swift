import ActivityKit
import Foundation
import HappyClawCore
import SwiftUI
import WidgetKit

// MARK: - Dynamic Island Compact / Minimal Primitives (RFC-0002 §3.4)

/// Reads iOS 27's `isDynamicIslandLimitedInWidth` when compiled with Swift 6.4+ SDKs;
/// safely evaluates to `false` on iOS 26.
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
/// Kept top-level (never nested inside a generic type) so Release `-O` avoids availability-metadata symbol issues.
@available(iOS 27.0, *)
struct HCIslandWidthIOS27<Content: View>: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    let content: (Bool) -> Content

    var body: some View {
        content(limited)
    }
}
#endif

/// Pure safe start-date helper using `.timeIntervalSinceReferenceDate` (zero `Date.>=` / `Date.<=`).
enum HCFleetElapsedClock {
    static func clampedStartDate(unixSeconds: Int64, now: Date = Date()) -> Date {
        let candidate = Date(timeIntervalSince1970: TimeInterval(unixSeconds))
        return candidate.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate ? candidate : now
    }

    static func earliestWorkingStartDate(in state: HCFleetState) -> Date? {
        guard !state.effectiveRedacted else { return nil }
        var earliest: Int64?
        for item in state.items where item.kind == .working {
            guard let since = item.since, since > 0 else { continue }
            if let current = earliest {
                if since < current { earliest = since }
            } else {
                earliest = since
            }
        }
        return earliest.map { clampedStartDate(unixSeconds: $0) }
    }
}

/// Bold rounded integer capped at `"99+"` that never wraps inside the Dynamic Island.
struct HCIslandNumber: View {
    let count: Int
    let color: Color
    var small: Bool = false

    private var label: String {
        count > 99 ? "99+" : "\(max(0, count))"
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

/// Crisp status symbol + colored count (or solid emerald dot + count for `.done`).
struct HCIslandPair: View {
    let symbol: String
    let count: Int
    let color: Color
    var isDot: Bool = false
    var small: Bool = false

    var body: some View {
        HStack(spacing: small ? HCIslandMetrics.smallGap : HCIslandMetrics.gap) {
            if isDot {
                let diameter = small ? HCIslandMetrics.smallDot : HCIslandMetrics.dot
                Circle()
                    .fill(color)
                    .frame(width: diameter, height: diameter)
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

/// 24pt stroked ring fallback used when `isDynamicIslandLimitedInWidth` is active for 2-digit counts (`10...99`).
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

/// Renders a single `HCIslandCell` in compact or small sizing.
struct HCIslandCellView: View {
    let cell: HCIslandCell
    var small: Bool = false

    var body: some View {
        let color = HCFleetPalette.tint(for: cell.glyph, onDark: true)
        switch cell.glyph {
        case .attention, .failed, .working:
            HCIslandPair(
                symbol: HCFleetSymbol.symbol(for: cell.glyph),
                count: cell.count,
                color: color,
                isDot: false,
                small: small
            )
            .accessibilityLabel(cell.accessibilityLabel)
        case .done:
            HCIslandPair(
                symbol: HCFleetSymbol.done,
                count: cell.count,
                color: color,
                isDot: true,
                small: small
            )
            .accessibilityLabel(cell.accessibilityLabel)
        case .idle:
            Image(systemName: HCFleetSymbol.idle)
                .font(HCIslandMetrics.symbolFont(small: small))
                .foregroundStyle(color)
                .accessibilityLabel(cell.accessibilityLabel)
        }
    }
}

/// Width-aware minimal / narrow-island glyph (`HCIslandPair` / 24pt `HCIslandRing` / `"99+"`).
struct HCIslandGlyph: View {
    let cell: HCIslandCell
    let limited: Bool

    var body: some View {
        let color = HCFleetPalette.tint(for: cell.glyph, onDark: true)
        if cell.glyph == .idle || cell.count <= 0 {
            Image(systemName: HCFleetSymbol.idle)
                .font(HCIslandMetrics.symbolFont(small: true))
                .foregroundStyle(color)
                .frame(width: HCIslandMetrics.limitedContent, height: HCIslandMetrics.limitedContent)
                .accessibilityLabel(cell.accessibilityLabel)
        } else if cell.count > 99 {
            Text("99+")
                .font(HCIslandMetrics.numberFont(small: true))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize()
                .accessibilityLabel(cell.accessibilityLabel)
        } else if limited && cell.count >= 10 {
            HCIslandRing(count: cell.count, color: color)
                .accessibilityLabel(cell.accessibilityLabel)
        } else {
            HCIslandCellView(cell: cell, small: true)
        }
    }
}

/// Compact trailing elapsed timer shown when only a single working category is active with a valid `since`.
struct HCCompactElapsedTimer: View {
    let startDate: Date

    var body: some View {
        HStack(spacing: HCIslandMetrics.gap) {
            Image(systemName: HCFleetSymbol.timer)
                .font(HCIslandMetrics.timerSymbolFont())
                .foregroundStyle(HCFleetPalette.working.dot(onDark: true))
            Text(timerInterval: startDate...Date.distantFuture, countsDown: false, showsHours: false)
                .font(HCIslandMetrics.timerNumberFont())
                .foregroundStyle(HCFleetPalette.working.text(onDark: true))
                .lineLimit(1)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: HCIslandMetrics.timerWidth, alignment: .trailing)
        }
    }
}

/// Compact leading side: `[22pt circular avatar] [bare colored count]` (collapses to avatar only when width-limited).
struct HCIslandLeading: View {
    let state: HCFleetState
    let look: HCFleetAvatarLook
    let isStale: Bool

    private var primaryCell: HCIslandCell? {
        HCFleetText.compactCells(for: state).first
    }

    private var mood: HCFleetAvatarMood {
        HCFleetAvatarMood.resolve(phase: state.phase, isStale: isStale)
    }

    var body: some View {
        HCIslandWidth { limited in
            HStack(spacing: HCIslandMetrics.faceGap) {
                HCFleetAvatarFace(
                    look: look,
                    mood: mood,
                    size: HCIslandMetrics.face
                )
                if !limited, let cell = primaryCell, cell.glyph != .idle, cell.count > 0 {
                    HCIslandNumber(
                        count: cell.count,
                        color: HCFleetPalette.tint(for: cell.glyph, onDark: true)
                    )
                    .accessibilityLabel(cell.accessibilityLabel)
                }
            }
            .padding(.leading, HCIslandMetrics.edge)
            .frame(maxWidth: limited ? HCIslandMetrics.limitedContent : HCIslandMetrics.compactContent, alignment: .leading)
        }
    }
}

/// Compact trailing side: secondary status pair, elapsed timer, or width-limited single glyph.
struct HCIslandTrailing: View {
    let state: HCFleetState

    private var cells: [HCIslandCell] {
        HCFleetText.compactCells(for: state)
    }

    var body: some View {
        HCIslandWidth { limited in
            Group {
                if limited {
                    if let primary = cells.first {
                        HCIslandGlyph(cell: primary, limited: true)
                    }
                } else if cells.count >= 2 {
                    HCIslandCellView(cell: cells[1], small: false)
                } else if state.phase == .working, let startDate = HCFleetElapsedClock.earliestWorkingStartDate(in: state) {
                    HCCompactElapsedTimer(startDate: startDate)
                } else if state.done > 0, cells.first?.glyph != .done {
                    HCIslandCellView(
                        cell: HCIslandCell(count: state.done, glyph: .done, accessibilityLabel: "\(state.done) 项已完成"),
                        small: false
                    )
                } else if let only = cells.first, only.glyph == .idle {
                    HCIslandCellView(cell: only, small: false)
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
    let look: HCFleetAvatarLook
    let isStale: Bool

    private var primaryCell: HCIslandCell {
        HCFleetText.compactCells(for: state).first
            ?? HCIslandCell(count: 0, glyph: .idle, accessibilityLabel: "空闲")
    }

    private var mood: HCFleetAvatarMood {
        HCFleetAvatarMood.resolve(phase: state.phase, isStale: isStale)
    }

    var body: some View {
        HCIslandWidth { limited in
            if primaryCell.glyph == .idle || primaryCell.count <= 0 {
                HCFleetAvatarFace(
                    look: look,
                    mood: mood,
                    size: HCIslandMetrics.limitedContent
                )
            } else {
                HCIslandGlyph(cell: primaryCell, limited: limited)
                    .frame(maxWidth: limited ? HCIslandMetrics.limitedContent : HCIslandMetrics.minimalContent)
            }
        }
    }
}

/// Static 48×4pt Capsule progress bar (zero repeating animations, high-contrast track on OLED black).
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
                .frame(
                    width: max(HCIslandMetrics.barHeight, HCIslandMetrics.bar * clamped),
                    height: HCIslandMetrics.barHeight
                )
        }
        .frame(width: HCIslandMetrics.bar, height: HCIslandMetrics.barHeight, alignment: .leading)
        .accessibilityHidden(true)
    }
}
