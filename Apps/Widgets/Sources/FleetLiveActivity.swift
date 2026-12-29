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
                .activityBackgroundTint(.clear)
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
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(rendered.headline)
                        .font(.headline)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    HCFleetCounts(state: rendered.state, onDark: true, vertical: true)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HCIslandExpandedBottom(rendered: rendered)
                }
            } compactLeading: {
                HCIslandMark(look: rendered.avatarLook, mood: rendered.mood, minimal: false)
            } compactTrailing: {
                HCIslandTrailing(state: rendered.state)
            } minimal: {
                HCIslandMark(look: rendered.avatarLook, mood: rendered.mood, minimal: true)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(HCFleetText.summaryLine(for: rendered.state))
            }
            .widgetURL(rendered.wholeDeepLinkURL)
            .keylineTint(rendered.keylineTint)
        }
        .supplementalActivityFamilies([.small])
    }
}

// MARK: - Local Privacy Gate Resolution

private struct HCFleetLiveActivityRenderState: Sendable {
    let state: HCFleetState
    let avatarLook: HCFleetAvatarLook
    let isStale: Bool
    let isRedacted: Bool

    var mood: HCFleetAvatarMood {
        HCFleetAvatarMood.resolve(phase: state.phase, isStale: isStale)
    }

    var headline: String {
        guard !isRedacted, let title = state.items.first?.title,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return HCFleetText.summaryLine(for: state)
        }
        return title
    }

    var keylineTint: Color? {
        switch mood {
        case .needsYou, .failed:
            return HCFleetPalette.tint(for: state.phase, onDark: true).opacity(0.55)
        default:
            return nil
        }
    }

    var wholeDeepLinkURL: URL {
        guard !isRedacted, let first = state.items.first else {
            return HCSystemRoute.pending.url
        }
        return HCFleetItemPresentation.deepLinkURL(for: first)
    }

    static func resolve(
        context: ActivityViewContext<HCFleetActivityAttributes>,
        now: Date = Date(),
        gateCache: HCWidgetPrivacyStore = .shared,
        lookCache: HCFleetAvatarLookCache = .shared
    ) -> HCFleetLiveActivityRenderState {
        let rawState = context.state
        let attrs = context.attributes
        let nowMs = HCWidgetPrivacyStore.currentTimeMs(now: now)
        let allowsPlaintext = gateCache.currentGate()?.allowsPlaintext(
            contentRedacted: rawState.effectiveRedacted,
            accountHash: attrs.accountHash,
            bindingTag: attrs.bindingTag,
            privacyEpoch: attrs.privacyEpoch,
            nowMs: nowMs
        ) == true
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

private struct HCFleetCounts: View {
    let state: HCFleetState
    let onDark: Bool
    var vertical = false

    private var cells: [HCIslandCell] {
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
        let compact = HCFleetText.compactCells(for: state).filter { $0.glyph != .idle }
        if vertical {
            VStack(alignment: .trailing, spacing: 2) {
                counts(compact)
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { counts(cells) }
                HStack(spacing: 8) { counts(compact) }
            }
        }
    }

    private func counts(_ items: [HCIslandCell]) -> some View {
        ForEach(items, id: \.glyph) { cell in
            HStack(spacing: 3) {
                Image(systemName: HCFleetSymbol.symbol(for: cell.glyph))
                    .foregroundStyle(HCFleetPalette.tint(for: cell.glyph, onDark: onDark))
                Text(cell.count > 99 ? "99+" : "\(cell.count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(cell.accessibilityLabel)
        }
    }
}

private struct HCFleetRowTimer: View {
    let unixSeconds: Int64

    var body: some View {
        let startDate = HCFleetElapsedClock.clampedStartDate(unixSeconds: unixSeconds)
        Text(timerInterval: startDate...Date.distantFuture, countsDown: false)
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .multilineTextAlignment(.trailing)
            .frame(maxWidth: HCIslandMetrics.expandedTimerWidth, alignment: .trailing)
    }
}

private struct HCFleetTaskRow: View {
    let item: HCFleetItem
    let onDark: Bool
    var singleLine = false

    private var tag: String? {
        item.isBackground == true ? HCFleetItemPresentation.backgroundTag : item.place
    }

    var body: some View {
        Link(destination: HCFleetItemPresentation.deepLinkURL(for: item)) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: HCIslandMetrics.gap) {
                    Image(systemName: HCFleetSymbol.symbol(for: item.kind))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(HCFleetPalette.dot(for: item.kind, onDark: onDark))
                        .frame(width: HCIslandMetrics.column)
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if let tag, !tag.isEmpty {
                        Text(tag)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .layoutPriority(-1)
                    }
                    Spacer(minLength: 0)
                    if item.kind == .working, let since = item.since, since > 0 {
                        HCFleetRowTimer(unixSeconds: since)
                    } else if let badge = HCFleetItemPresentation.badgeTitle(for: item.kind) {
                        Text(badge)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
                if !singleLine && HCFleetItemPresentation.isTwoLineRow(item) {
                    HStack {
                        Text(HCFleetItemPresentation.detailLine(for: item))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if item.kind == .working, let fraction = item.progress?.fraction {
                            Spacer(minLength: 4)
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
            .lineLimit(1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Expanded Bottom & Lock Screen / Watch Small Card

private struct HCIslandExpandedBottom: View {
    let rendered: HCFleetLiveActivityRenderState

    var body: some View {
        VStack(alignment: .leading, spacing: HCIslandMetrics.packedRowGap) {
            if rendered.isRedacted {
                Label(HCFleetItemPresentation.redactedCaption, systemImage: HCFleetSymbol.locked)
                    .foregroundStyle(.secondary)
            } else if let first = rendered.state.items.first {
                let detail = HCFleetItemPresentation.detailLine(for: first)
                let hasTimer = first.kind == .working && (first.since ?? 0) > 0
                let showDetail = hasTimer || (detail != rendered.headline && (
                    rendered.state.items.count == 1 || first.detail != nil || HCFleetItemPresentation.isTwoLineRow(first)
                ))
                if showDetail {
                    Link(destination: rendered.wholeDeepLinkURL) {
                        HStack {
                            if detail != rendered.headline {
                                Text(detail)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            if hasTimer, let since = first.since {
                                HCFleetRowTimer(unixSeconds: since)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                ForEach(rendered.state.items.dropFirst().prefix(showDetail ? 1 : 2)) { item in
                    HCFleetTaskRow(item: item, onDark: true, singleLine: true)
                }
            }
            if rendered.isStale {
                Label(HCFleetItemPresentation.staleBanner, systemImage: HCFleetSymbol.stale)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.top, HCIslandMetrics.rowsTop)
        .padding(.horizontal, 6)
    }
}

private struct HCFleetLockScreenCard: View {
    @Environment(\.colorScheme) private var colorScheme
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
            HStack(spacing: HCIslandMetrics.gap) {
                HCFleetAvatarFace(
                    look: rendered.avatarLook,
                    mood: rendered.mood,
                    size: HCIslandMetrics.column,
                    showsBadge: false
                )
                Text("HappyClaw")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Spacer(minLength: 8)
                if rendered.isStale {
                    Label(HCFleetItemPresentation.staleBanner, systemImage: HCFleetSymbol.stale)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    HCFleetCounts(state: rendered.state, onDark: colorScheme == .dark)
                }
            }

            if rendered.isStale {
                EmptyView()
            } else if rendered.isRedacted {
                HStack(spacing: HCIslandMetrics.gap) {
                    Image(systemName: HCFleetSymbol.locked)
                        .font(.caption)
                        .frame(width: HCIslandMetrics.column)
                    Text("\(HCFleetText.summaryLine(for: rendered.state)) · \(HCFleetItemPresentation.redactedCaption)")
                        .font(.subheadline)
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
            } else if !visibleItems.isEmpty {
                VStack(alignment: .leading, spacing: isPacked ? HCIslandMetrics.packedRowGap : 6) {
                    ForEach(visibleItems) { item in
                        HCFleetTaskRow(item: item, onDark: colorScheme == .dark)
                    }
                    if hidden > 0 {
                        Text("还有 \(hidden) 项")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, HCIslandMetrics.rowInset)
                    }
                }
            } else {
                Text(HCFleetText.summaryLine(for: rendered.state))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.leading, HCIslandMetrics.rowInset)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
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
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !rendered.isRedacted, !rendered.isStale, let first = rendered.state.items.first {
                    Text(first.title)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .widgetURL(rendered.wholeDeepLinkURL)
    }
}
