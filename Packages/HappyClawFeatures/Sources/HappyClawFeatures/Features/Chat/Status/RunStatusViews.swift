import PhotosUI
import HappyClawChatUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Formats live streaming elapsed duration cleanly (`0:05`, `1:02`, `1:02:05`).
enum HCStreamingElapsedFormatter {
    static func format(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let mins = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
}

/// Deterministic visibility rules for floating chat scroll chrome above the composer (FLP-498).
///
/// - Never floats a duplicate `RunStatusBar` pill above the composer (the live `StreamingTurnRow`
///   already displays phase + elapsed timer inline when at the bottom, preventing overlapping
///   "思考中" pills over the avatar/timer).
/// - When scrolled away from the bottom (or away from a live turn), shows only a single circular
///   native `.glass` `↓` button with a subtle running indicator dot when streaming.
enum ChatFloatingScrollAccessoryPolicy {
    static func showsFloatingRunStatusBar(showsLiveTurn: Bool, isNearBottom: Bool) -> Bool {
        false
    }

    static func showsJumpToBottomButton(
        showsJumpToBottom: Bool,
        showsLiveTurn: Bool,
        isNearBottom: Bool,
        hideJumpButton: Bool
    ) -> Bool {
        guard !hideJumpButton else { return false }
        return showsJumpToBottom || (showsLiveTurn && !isNearBottom)
    }

    static func showsLiveRunIndicatorDot(
        showsLiveTurn: Bool,
        isNearBottom: Bool,
        unseenCount: Int,
        hasUnseenBottomContent: Bool
    ) -> Bool {
        guard unseenCount <= 0 else { return false }
        return hasUnseenBottomContent || (showsLiveTurn && !isNearBottom)
    }
}

/// Floating RunStatusBar pill matching Web's live phase + elapsed timer badge above the composer.
struct RunStatusBar: View {
    @Environment(\.hcPalette) private var palette
    let status: ChatLiveRunStatusState
    var isStopping: Bool = false
    var interactive: Bool = true

    private var statusColor: Color {
        if isStopping { return palette.warning }
        if status.isInterrupted { return palette.textMuted }
        return palette.accent
    }

    private var labelText: String {
        if isStopping { return "正在停止…" }
        return status.phaseLabel
    }

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
                .fixedSize()
                .padding(.top, 4)
                .accessibilityLabel(isStopping ? "正在停止" : (status.isInterrupted ? "已停止" : "运行中"))
            Text(labelText)
                .hcFont(.caption, weight: .semibold)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            RunStatusElapsedText(startedAt: status.runStartedAt, frozenAt: status.interruptedAt)
        }
        .frame(minHeight: 16)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }
}

/// Elapsed seconds for `RunStatusBar`. A stopped run renders static text and runs no timeline.
struct RunStatusElapsedText: View {
    @Environment(\.hcPalette) private var palette
    let startedAt: Date?
    let frozenAt: Date?

    var body: some View {
        if let frozenAt {
            label(at: frozenAt)
        } else if startedAt == nil {
            // Nothing to count yet: static text, no 1Hz timeline.
            label(at: .now)
        } else {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                label(at: context.date)
            }
        }
    }

    static func seconds(startedAt: Date?, at date: Date) -> Int {
        guard let startedAt else { return 0 }
        return max(0, Int(date.timeIntervalSince(startedAt)))
    }

    private func label(at date: Date) -> some View {
        Text(HCStreamingElapsedFormatter.format(seconds: Self.seconds(startedAt: startedAt, at: date)))
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(palette.textMuted)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
    }
}

/// Isolated 1Hz elapsed-time label so `TimelineView` invalidates ONLY this tiny timer text
/// instead of re-evaluating the entire `StreamingTurnRow` and its tool steps every second.
struct HCElapsedTimerLabel: View {
    @Environment(\.hcPalette) private var palette
    let startedAt: Date
    var prefix: String? = nil

    /// Mac: the system timer text redraws only its digits (m:ss, the format of the frozen pill too); the periodic
    /// timeline re-ran this label's body every second inside the live reply row. iOS keeps its "思考中 · 12s".
    var body: some View {
        if HCPlatform.isMac {
            timerContent(Text(timerInterval: Self.interval(startedAt: startedAt), countsDown: false))
        } else {
            TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
                let sec = max(0, Int(ctx.date.timeIntervalSince(startedAt)))
                if let prefix {
                    timerContent(Text(sec > 0 ? "\(prefix) · \(sec)s" : prefix), prefixed: false)
                } else {
                    timerContent(Text(HCStreamingElapsedFormatter.format(seconds: sec)))
                }
            }
        }
    }

    /// From the start (never later than now) to the far future, so the count keeps going up.
    static func interval(startedAt: Date, now: Date = .now) -> ClosedRange<Date> {
        min(startedAt, now)...Date.distantFuture
    }

    @ViewBuilder
    private func timerContent(_ timer: Text, prefixed: Bool = true) -> some View {
        if let prefix {
            Group { prefixed ? Text("\(prefix) · \(timer)") : timer }
                .font(ChatTraceStyle.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        } else {
            timer
                .font(ChatTraceStyle.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(palette.textMuted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                // Mac: plain muted digits beside the header, no capsule.
                .padding(.horizontal, HCPlatform.isMac ? 0 : 7)
                .padding(.vertical, HCPlatform.isMac ? 0 : 3)
                .background(
                    Capsule()
                        .fill(palette.surface.opacity(palette.isDark ? 0.85 : 0.95))
                        .overlay(
                            Capsule()
                                .strokeBorder(palette.border.opacity(0.6), lineWidth: 0.5)
                        )
                        .opacity(HCPlatform.isMac ? 0 : 1)
                )
        }
    }
}

/// Pure helper resolving SwiftUI `TextField(..., axis: .vertical)` Return-key behavior on iOS:
