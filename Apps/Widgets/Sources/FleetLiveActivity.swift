import ActivityKit
import Foundation
import HappyClawCore
import HappyClawKit
import SwiftUI
import WidgetKit

// MARK: - Fleet Live Activity (RFC-0002 §2.5 / §3.4)

struct HappyClawFleetLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: HCFleetActivityAttributes.self) { context in
            let rendered = HCFleetLiveActivityRenderState.resolve(context: context)
            HCFleetLockScreenCard(rendered: rendered)
                .dynamicTypeSize(...DynamicTypeSize.large)
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(HCFleetPalette.needsYou.dot(onDark: true))
        } dynamicIsland: { context in
            let rendered = HCFleetLiveActivityRenderState.resolve(context: context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HCFleetAvatarFace(
                        look: rendered.avatarLook,
                        mood: rendered.mood,
                        size: HCIslandMetrics.expandedFace
                    )
                    .padding(.leading, 6)
                }
                DynamicIslandExpandedRegion(.trailing, priority: 1) {
                    HCFleetCountsRow(state: rendered.state, onDark: true, verbose: false)
                        .padding(.trailing, 6)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HCIslandExpandedBottom(rendered: rendered)
                }
            } compactLeading: {
                HCIslandLeading(
                    state: rendered.state,
                    look: rendered.avatarLook,
                    isStale: rendered.isStale
                )
            } compactTrailing: {
                HCIslandTrailing(state: rendered.state)
            } minimal: {
                HCIslandMinimal(
                    state: rendered.state,
                    look: rendered.avatarLook,
                    isStale: rendered.isStale
                )
            }
            .widgetURL(rendered.wholeDeepLinkURL)
            .keylineTint(HCFleetPalette.tint(for: rendered.state.phase, onDark: true))
        }
        .supplementalActivityFamilies([.small])
    }
}

// MARK: - 7-Point Local Privacy Gate Resolution

private struct HCFleetLiveActivityRenderState: Sendable {
    let state: HCFleetState
    let avatarLook: HCFleetAvatarLook
    let isStale: Bool
    let isRedacted: Bool

    var mood: HCFleetAvatarMood {
        HCFleetAvatarMood.resolve(phase: state.phase, isStale: isStale)
    }

    var wholeDeepLinkURL: URL {
        guard !isRedacted, let first = state.items.first else {
            return HCSystemRoute.pending.url
        }
        return HCFleetItemPresentation.deepLinkURL(for: first)
    }

    /// Evaluates the full 7-point `HCFleetLocalPrivacyGateCache` gate before rendering any text or link:
    /// 1) `contentState.effectiveRedacted == false` (`redacted == false && v <= 2`)
    /// 2) `gate.redacted == false`
    /// 3) `nowMs >= gate.updatedAtMs && nowMs < gate.leaseExpiresAtMs`
    /// 4) `gate.accountHash == attributes.accountHash`
    /// 5) `gate.bindingTag == attributes.bindingTag`
    /// 6) `attributes.privacyEpoch >= gate.minAllowedPrivacyEpoch`
    /// 7) `!revoked && allowed`
    static func resolve(
        context: ActivityViewContext<HCFleetActivityAttributes>,
        now: Date = Date(),
        gateCache: HCFleetLocalPrivacyGateCache = .shared,
        lookCache: HCFleetAvatarLookCache = .shared
    ) -> HCFleetLiveActivityRenderState {
        let rawState = context.state
        let attrs = context.attributes
        let nowMs = HCFleetLocalPrivacyGateCache.currentTimeMs(now: now)
        let allowsPlaintext = gateCache.allowsLiveActivityPlaintext(
            contentRedacted: rawState.effectiveRedacted,
            accountHash: attrs.accountHash,
            bindingTag: attrs.bindingTag,
            fleetInstanceId: attrs.fleetInstanceId,
            privacyEpoch: attrs.privacyEpoch,
            nowMs: nowMs
        )
        let effectiveState = allowsPlaintext ? rawState : rawState.redactedCopy()
        let look = HCFleetAvatarLookResolver.resolve(
            stateLook: effectiveState.avatarLook,
            accountHash: attrs.accountHash,
            allowPersonalizedLook: allowsPlaintext,
            cache: lookCache
        )
        return HCFleetLiveActivityRenderState(
            state: effectiveState,
            avatarLook: look,
            isStale: context.isStale,
            isRedacted: !allowsPlaintext
        )
    }
}

// MARK: - Presentation Helpers

private enum HCFleetItemPresentation {
    static let staleBanner = "等待服务器同步…"
    static let redactedCaption = "已开启隐私保护"
    static let backgroundTag = "后台"

    static func deepLinkURL(for item: HCFleetItem) -> URL {
        guard let raw = item.deepLink,
              let url = URL(string: raw),
              HCSystemRoute.parse(url) != nil else {
            return HCSystemRoute.pending.url
        }
        return url
    }

    static func detailLine(for item: HCFleetItem) -> String {
        var parts: [String] = []
        if let phase = item.workflowPhase, !phase.isEmpty {
            parts.append(phase)
        }
        if let progress = item.progress {
            parts.append("\(progress.done)/\(progress.total)")
        }
        if let detail = item.detail, !detail.isEmpty {
            parts.append(detail)
        }
        if parts.isEmpty {
            return HCFleetText.genericRedactedTitle(for: item.kind)
        }
        return parts.joined(separator: " · ")
    }

    static func badgeTitle(for kind: HCFleetItemKind) -> String? {
        switch kind {
        case .question: return "待回答"
        case .approval: return "待批准"
        case .blocked: return "待跟进"
        case .failed: return "异常"
        case .done: return "完成"
        case .working, .unknown: return nil
        }
    }

    static func countLabel(for glyph: HCIslandGlyphLook, count: Int) -> String {
        let clamped = count > 99 ? "99+" : "\(count)"
        switch glyph {
        case .attention: return "\(clamped) 待处理"
        case .failed: return "\(clamped) 异常"
        case .working: return "\(clamped) 运行中"
        case .done: return "\(clamped) 已完成"
        case .idle: return "待命"
        }
    }

    static func isTwoLineRow(_ item: HCFleetItem) -> Bool {
        if item.kind.isNeedsYou || item.kind == .failed {
            return true
        }
        if item.kind == .working && (item.isBackground == true || item.progress != nil || item.workflowPhase != nil) {
            return true
        }
        return false
    }

    static func hiddenCount(state: HCFleetState, showing: Int) -> Int {
        let total = max(state.totalActiveCount + state.done, state.items.count)
        return max(0, total - showing)
    }

    static func lockScreenMaxRows(state: HCFleetState, isStale: Bool) -> Int {
        if isStale || state.effectiveRedacted { return 2 }
        let firstThree = Array(state.items.prefix(3))
        let hasTwoLine = firstThree.contains { isTwoLineRow($0) }
        return hasTwoLine ? 2 : 3
    }
}

// MARK: - Counts Row & Task Row

private struct HCFleetCountsRow: View {
    let state: HCFleetState
    let onDark: Bool
    var verbose: Bool = false

    private var chips: [HCIslandCell] {
        var result: [HCIslandCell] = []
        if state.needsYou > 0 {
            result.append(HCIslandCell(count: state.needsYou, glyph: .attention, accessibilityLabel: "\(state.needsYou) 项待处理"))
        }
        if state.failed > 0 {
            result.append(HCIslandCell(count: state.failed, glyph: .failed, accessibilityLabel: "\(state.failed) 项异常"))
        }
        if state.working > 0 {
            result.append(HCIslandCell(count: state.working, glyph: .working, accessibilityLabel: "\(state.working) 项执行中"))
        }
        if state.done > 0 {
            result.append(HCIslandCell(count: state.done, glyph: .done, accessibilityLabel: "\(state.done) 项已完成"))
        }
        return result
    }

    var body: some View {
        if chips.isEmpty {
            Text(HCFleetText.summaryLine(for: state))
                .font(.caption.weight(.semibold))
                .foregroundStyle(onDark ? Color.white.opacity(0.68) : .secondary)
                .lineLimit(1)
        } else {
            HStack(spacing: 10) {
                ForEach(Array(chips.enumerated()), id: \.offset) { _, cell in
                    chipView(for: cell)
                }
            }
            .fixedSize()
        }
    }

    private func chipView(for cell: HCIslandCell) -> some View {
        let color = HCFleetPalette.tint(for: cell.glyph, onDark: onDark)
        let text = verbose
            ? HCFleetItemPresentation.countLabel(for: cell.glyph, count: cell.count)
            : (cell.count > 99 ? "99+" : "\(cell.count)")
        return HStack(spacing: 4) {
            if cell.glyph == .done {
                Circle()
                    .fill(color)
                    .frame(width: HCIslandMetrics.dot, height: HCIslandMetrics.dot)
            } else {
                Image(systemName: HCFleetSymbol.symbol(for: cell.glyph))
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
        .accessibilityLabel(cell.accessibilityLabel)
    }
}

private struct HCFleetRowTimer: View {
    let unixSeconds: Int64
    let onDark: Bool

    var body: some View {
        let startDate = HCFleetElapsedClock.clampedStartDate(unixSeconds: unixSeconds)
        Text(timerInterval: startDate...Date.distantFuture, countsDown: false)
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(HCFleetPalette.working.text(onDark: onDark))
            .lineLimit(1)
            .multilineTextAlignment(.trailing)
            .frame(maxWidth: HCIslandMetrics.expandedTimerWidth, alignment: .trailing)
    }
}

private struct HCFleetTaskRow: View {
    let item: HCFleetItem
    let onDark: Bool

    private var dotColor: Color { HCFleetPalette.dot(for: item.kind, onDark: onDark) }
    private var titleColor: Color { onDark ? .white : .primary }
    private var mutedColor: Color { onDark ? Color.white.opacity(0.65) : .secondary }

    private var showsProgressLayout: Bool {
        item.kind == .working && (item.isBackground == true || item.progress != nil || item.workflowPhase != nil)
    }

    var body: some View {
        Link(destination: HCFleetItemPresentation.deepLinkURL(for: item)) {
            Group {
                if showsProgressLayout {
                    workflowOrBackgroundRow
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
                    if let place = item.place, !place.isEmpty {
                        Text(place)
                            .font(.caption2)
                            .foregroundStyle(mutedColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(-1)
                    }
                }
                if item.kind.isNeedsYou || item.kind == .failed {
                    Text(HCFleetItemPresentation.detailLine(for: item))
                        .font(.caption)
                        .foregroundStyle(item.kind == .failed ? HCFleetPalette.failed.text(onDark: onDark) : mutedColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 4)
            trailingView
        }
    }

    private var workflowOrBackgroundRow: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                statusDot
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    let tag = item.isBackground == true ? HCFleetItemPresentation.backgroundTag : (item.place ?? "")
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
                trailingView
            }

            HStack(spacing: 8) {
                Text(HCFleetItemPresentation.detailLine(for: item))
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
    private var trailingView: some View {
        if item.kind == .working, let since = item.since, since > 0 {
            HCFleetRowTimer(unixSeconds: since, onDark: onDark)
        } else if let badge = HCFleetItemPresentation.badgeTitle(for: item.kind) {
            Text(badge)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(HCFleetPalette.text(for: item.kind, onDark: onDark))
                .lineLimit(1)
                .fixedSize()
        }
    }
}

// MARK: - Expanded Bottom & Lock Screen / Watch Small Card

private struct HCIslandExpandedBottom: View {
    let rendered: HCFleetLiveActivityRenderState
    private let maxVisibleRows = 2

    var body: some View {
        let visibleItems = rendered.isRedacted ? [] : Array(rendered.state.items.prefix(maxVisibleRows))
        let hidden = HCFleetItemPresentation.hiddenCount(state: rendered.state, showing: visibleItems.count)
        let isPacked = visibleItems.contains { HCFleetItemPresentation.isTwoLineRow($0) } && (visibleItems.count >= 2 || hidden > 0)

        VStack(alignment: .leading, spacing: isPacked ? HCIslandMetrics.packedRowGap : HCIslandMetrics.rowGap) {
            if rendered.isRedacted {
                HStack(spacing: 6) {
                    Image(systemName: HCFleetSymbol.locked)
                        .font(.caption2)
                    Text(HCFleetText.summaryLine(for: rendered.state))
                        .font(.subheadline.weight(.medium))
                }
                .foregroundStyle(Color.white.opacity(0.78))
                .padding(.leading, HCIslandMetrics.rowInset)
            } else if visibleItems.isEmpty {
                Text(HCFleetText.summaryLine(for: rendered.state))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .padding(.leading, HCIslandMetrics.rowInset)
            } else {
                ForEach(visibleItems) { item in
                    HCFleetTaskRow(item: item, onDark: true)
                }
                if hidden > 0 {
                    Text("还有 \(hidden) 项")
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.55))
                        .padding(.leading, HCIslandMetrics.rowInset)
                }
            }

            if rendered.isStale {
                HStack(spacing: 4) {
                    Image(systemName: HCFleetSymbol.stale)
                    Text(HCFleetItemPresentation.staleBanner)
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

private struct HCFleetLockScreenCard: View {
    @Environment(\.activityFamily) private var activityFamily
    let rendered: HCFleetLiveActivityRenderState

    var body: some View {
        if activityFamily == .small {
            watchSmallCard
        } else {
            phoneLockScreenCard
        }
    }

    private var phoneLockScreenCard: some View {
        let maxRows = HCFleetItemPresentation.lockScreenMaxRows(state: rendered.state, isStale: rendered.isStale)
        let visibleItems = (rendered.isRedacted || rendered.isStale) ? [] : Array(rendered.state.items.prefix(maxRows))
        let hidden = HCFleetItemPresentation.hiddenCount(state: rendered.state, showing: visibleItems.count)
        let isPacked = rendered.isStale || visibleItems.count >= 3 || visibleItems.contains { HCFleetItemPresentation.isTwoLineRow($0) }

        return VStack(alignment: .leading, spacing: isPacked ? 6 : 8) {
            HStack(spacing: 10) {
                HCFleetAvatarFace(
                    look: rendered.avatarLook,
                    mood: rendered.mood,
                    size: HCIslandMetrics.lockFace
                )

                Text("HappyClaw")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if rendered.isStale {
                    Label(HCFleetItemPresentation.staleBanner, systemImage: HCFleetSymbol.stale)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.65))
                        .lineLimit(1)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HCFleetCountsRow(state: rendered.state, onDark: true, verbose: true)
                        HCFleetCountsRow(state: rendered.state, onDark: true, verbose: false)
                    }
                }
            }

            if rendered.isStale {
                EmptyView()
            } else if rendered.isRedacted {
                HStack(spacing: 6) {
                    Image(systemName: HCFleetSymbol.locked)
                        .font(.caption)
                    Text("\(HCFleetText.summaryLine(for: rendered.state)) · \(HCFleetItemPresentation.redactedCaption)")
                        .font(.subheadline)
                        .lineLimit(1)
                }
                .foregroundStyle(Color.white.opacity(0.75))
            } else if !visibleItems.isEmpty {
                VStack(alignment: .leading, spacing: isPacked ? HCIslandMetrics.packedRowGap : 6) {
                    ForEach(visibleItems) { item in
                        HCFleetTaskRow(item: item, onDark: true)
                    }
                    if hidden > 0 {
                        Text("还有 \(hidden) 项")
                            .font(.caption)
                            .foregroundStyle(Color.white.opacity(0.55))
                            .padding(.leading, HCIslandMetrics.rowInset)
                    }
                }
            } else {
                Text(HCFleetText.summaryLine(for: rendered.state))
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.72))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .widgetURL(rendered.wholeDeepLinkURL)
    }

    private var watchSmallCard: some View {
        HStack(spacing: 8) {
            HCFleetAvatarFace(
                look: rendered.avatarLook,
                mood: rendered.mood,
                size: 24
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(HCFleetText.summaryLine(for: rendered.state))
                    .font(.caption.weight(.bold))
                    .foregroundStyle(HCFleetPalette.tint(for: rendered.state.phase, onDark: true))
                    .lineLimit(1)
                if !rendered.isRedacted, !rendered.isStale, let first = rendered.state.items.first {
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
        .widgetURL(rendered.wholeDeepLinkURL)
    }
}
