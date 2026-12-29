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
}

/// Compact leading and minimal share the same mark, including on a width-limited island.
struct HCIslandMark: View {
    let look: HCFleetAvatarLook
    let mood: HCFleetAvatarMood
    let minimal: Bool

    var body: some View {
        HCIslandWidth { limited in
            let width = minimal ? HCIslandMetrics.minimalContent : HCIslandMetrics.compactContent
            HCFleetAvatarFace(look: look, mood: mood, size: HCIslandMetrics.face)
                .padding(.leading, minimal ? 0 : HCIslandMetrics.edge)
                .frame(maxWidth: limited ? HCIslandMetrics.limitedContent : width, alignment: minimal ? .center : .leading)
        }
    }
}

struct HCIslandTrailing: View {
    let state: HCFleetState

    var body: some View {
        HCIslandWidth { limited in
            if let cell = HCFleetText.compactCells(for: state).first {
                HCIslandGlyph(cell: cell, limited: limited)
                    .foregroundStyle(HCFleetPalette.tint(for: cell.glyph, onDark: true))
                    .accessibilityLabel(cell.accessibilityLabel)
                    .padding(.trailing, limited ? 0 : HCIslandMetrics.edge)
                    .frame(maxWidth: limited ? HCIslandMetrics.limitedContent : HCIslandMetrics.compactContent, alignment: .trailing)
            }
        }
    }
}

private struct HCIslandGlyph: View {
    let cell: HCIslandCell
    let limited: Bool

    var body: some View {
        if cell.glyph == .idle || cell.count <= 0 {
            Image(systemName: HCFleetSymbol.symbol(for: cell.glyph))
                .font(.footnote.weight(.medium))
        } else if cell.count > 99 {
            Text("99+")
                .font(limited ? .caption2.bold() : .subheadline.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        } else if limited && cell.count >= 10 {
            Circle()
                .strokeBorder(lineWidth: HCIslandMetrics.ring)
                .frame(width: HCIslandMetrics.limitedContent, height: HCIslandMetrics.limitedContent)
                .overlay {
                    Text("\(cell.count)")
                        .font(.caption.bold().monospacedDigit())
                }
        } else {
            Text("\(cell.count)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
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
