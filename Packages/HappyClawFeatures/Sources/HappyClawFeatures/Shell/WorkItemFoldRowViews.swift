import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Actions of the background-task fold lines under a parent conversation row.
struct WorkItemFoldCallbacks {
    /// Expands or folds a parent's group (parent row id).
    let onToggleFold: (String) -> Void
    /// Shows or hides the 已结束 part of a parent's group (parent row id).
    let onToggleEnded: (String) -> Void
    let onOpenChild: (WorkItemChildRowViewState) -> Void
    /// Called after the user confirmed.
    let onStopChild: (WorkItemChildRowViewState) -> Void
    let onOpenQueue: () -> Void
    /// Non-blocking touch-down prefetch hook for worker child sessions.
    var onPrefetchChild: (@MainActor (WorkItemChildRowViewState) -> Void)? = nil
}

enum WorkItemFoldMetrics {
    static let cardInsets = EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 16)
    /// Height of every fold line on iPhone / iPad (with `cardInsets`: the 44 pt tap target).
    static let cardLineHeight: CGFloat = 40
}

/// Pure content of a work-item fold line (without `List` swipe/context modifiers), wrapped in an
/// `HStack` so SwiftUI `List` sees one concrete row type inside `SessionFeedListRow`.
struct WorkItemFoldEntryContentView: View {
    let state: WorkItemFoldEntryViewState
    let palette: HappyClawPalette
    var isCompactDesktop = false
    var showsSelection = true
    let callbacks: WorkItemFoldCallbacks

    var body: some View {
        HStack(spacing: 0) {
            switch state {
            case .disclosure(let disclosure):
                WorkItemDisclosureLine(state: disclosure, palette: palette, isCompactDesktop: isCompactDesktop) {
                    callbacks.onToggleFold(disclosure.parentRowId)
                }
            case .child(let child):
                WorkItemChildRowContent(
                    state: child,
                    palette: palette,
                    isCompactDesktop: isCompactDesktop,
                    tintsSelection: showsSelection,
                    callbacks: callbacks
                )
            case .endedToggle(let toggle):
                WorkItemEndedEntryLine(
                    toggle: toggle, palette: palette, isCompactDesktop: isCompactDesktop, callbacks: callbacks
                )
            }
        }
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }
}

/// One fold line: the "后台任务 N" disclosure, a worker child row, or "已结束 N".
///
/// Lines sit indented under the parent's title, so the group reads as a tree. Like the conversation
/// rows they take only `Equatable` values and callbacks. Wrapped in `HStack` so even standalone
/// callers inside a `List` keep one fixed row view type.
struct WorkItemFoldEntryView: View, Equatable {
    let state: WorkItemFoldEntryViewState
    let palette: HappyClawPalette
    var isCompactDesktop = false
    /// Tint the selected child: only beside a detail column (iPad split view, Mac sidebar).
    var showsSelection = true
    let callbacks: WorkItemFoldCallbacks

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state && lhs.isCompactDesktop == rhs.isCompactDesktop
            && lhs.showsSelection == rhs.showsSelection && lhs.palette == rhs.palette
    }

    var body: some View {
        HStack(spacing: 0) {
            switch state {
            case .disclosure(let disclosure):
                WorkItemDisclosureLine(state: disclosure, palette: palette, isCompactDesktop: isCompactDesktop) {
                    callbacks.onToggleFold(disclosure.parentRowId)
                }
            case .child(let child):
                WorkItemChildRow(
                    state: child, palette: palette, isCompactDesktop: isCompactDesktop,
                    tintsSelection: showsSelection, callbacks: callbacks
                )
            case .endedToggle(let toggle):
                WorkItemEndedEntryLine(
                    toggle: toggle, palette: palette, isCompactDesktop: isCompactDesktop, callbacks: callbacks
                )
            }
        }
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }
}

/// Match the compact status ring and reserve one nesting step for child rows.
private struct FoldLeadColumn<Content: View>: View {
    let isCompactDesktop: Bool
    @ViewBuilder let content: Content
    @ScaledMetric(relativeTo: .body) private var dot: CGFloat = 8

    var body: some View {
        content.frame(width: isCompactDesktop ? 14 : dot + 3)
    }
}

private extension View {
    /// Separator tint of the fold lines. Insets are set where the line enters the `List`
    /// (`WorkItemFoldMetrics.cardInsets`): set here, behind the entry's `switch`, they are lost.
    func workItemFoldCell(palette: HappyClawPalette) -> some View {
        listRowSeparatorTint(palette.border.opacity(0.6))
    }
}

private struct FoldChevron: View {
    let isExpanded: Bool
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "chevron.right")
            .font(isCompactDesktop ? Font.hc(.micro, weight: .semibold) : .caption2.weight(.semibold))
            .foregroundStyle(palette.textMuted)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: isExpanded)
            .accessibilityHidden(true)
    }
}

/// "▸ 后台任务 3 · 1 个待你处理": waiting beats running, a finished group stays quiet.
struct WorkItemDisclosureLine: View {
    let state: WorkItemDisclosureViewState
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    let onToggle: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button {
            HCHaptics.selection()
            onToggle()
        } label: {
            HStack(spacing: isCompactDesktop ? 5 : 8) {
                FoldLeadColumn(isCompactDesktop: isCompactDesktop) {
                    FoldChevron(isExpanded: state.isExpanded, palette: palette, isCompactDesktop: isCompactDesktop)
                }
                Image(systemName: "square.stack.3d.up")
                    .font(isCompactDesktop ? Font.hc(.micro, weight: .medium) : .caption.weight(.medium))
                    .foregroundStyle(emphasisColor ?? palette.textMuted)
                Text(state.title)
                    .font(isCompactDesktop ? Font.hc(.caption, weight: .regular) : .footnote.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                    .monospacedDigit()
                if let rollup = state.rollupText, let emphasisColor {
                    Text("· \(rollup)")
                        .font(isCompactDesktop ? Font.hc(.caption, weight: .medium) : .footnote.weight(.semibold))
                        .foregroundStyle(emphasisColor)
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
            }
            // Accessibility sizes wrap "后台任务 3 · 1 个待你处理" instead of cutting the rollup.
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            .frame(minHeight: isCompactDesktop ? 24 : WorkItemFoldMetrics.cardLineHeight)
            .padding(.horizontal, isCompactDesktop ? 8 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.accessibilityLabel)
        .accessibilityValue(state.accessibilityValue)
        .accessibilityHint(state.isExpanded ? "收起后台任务" : "展开后台任务")
        .accessibilityIdentifier(state.accessibilityId)
        .workItemFoldCell(palette: palette)
    }

    private var emphasisColor: Color? {
        switch state.emphasis {
        case .needsYou: return palette.warning
        case .running: return palette.accent
        case .quiet: return nil
        }
    }
}

private struct WorkItemEndedEntryLine: View {
    let toggle: WorkItemEndedToggleViewState
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    let callbacks: WorkItemFoldCallbacks

    var body: some View {
        if WorkItemEndedInlineCapPolicy.isOverflowToggle(toggle) {
            Button {
                HCHaptics.selection()
                callbacks.onOpenQueue()
            } label: {
                HStack(spacing: isCompactDesktop ? 5 : 8) {
                    FoldLeadColumn(isCompactDesktop: isCompactDesktop) { Color.clear.frame(height: 1) }
                    Text("查看全部 \(toggle.count) 条后台任务")
                        .lineLimit(1)
                    Image(systemName: "chevron.forward")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                    Spacer(minLength: 0)
                }
                .font(isCompactDesktop ? Font.hc(.caption, weight: .medium) : .footnote.weight(.medium))
                .foregroundStyle(palette.accent)
                .frame(minHeight: isCompactDesktop ? 24 : WorkItemFoldMetrics.cardLineHeight)
                .padding(.horizontal, isCompactDesktop ? 8 : 0)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(toggle.accessibilityId)
            .workItemFoldCell(palette: palette)
        } else {
            WorkItemEndedToggleLine(state: toggle, palette: palette, isCompactDesktop: isCompactDesktop) {
                callbacks.onToggleEnded(toggle.parentRowId)
            }
        }
    }
}

/// "▸ 已结束 2" inside an expanded group that still has unfinished tasks.
struct WorkItemEndedToggleLine: View {
    let state: WorkItemEndedToggleViewState
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    let onToggle: () -> Void

    var body: some View {
        Button {
            HCHaptics.selection()
            onToggle()
        } label: {
            HStack(spacing: isCompactDesktop ? 5 : 8) {
                FoldLeadColumn(isCompactDesktop: isCompactDesktop) { Color.clear.frame(height: 1) }
                FoldChevron(isExpanded: state.isExpanded, palette: palette, isCompactDesktop: isCompactDesktop)
                    .frame(width: isCompactDesktop ? 12 : 18)
                Text(state.title)
                    .font(isCompactDesktop ? Font.hc(.micro, weight: .medium) : .caption.weight(.medium))
                    .foregroundStyle(palette.textMuted)
                    .monospacedDigit()
                Spacer(minLength: 0)
            }
            .frame(minHeight: isCompactDesktop ? 22 : WorkItemFoldMetrics.cardLineHeight)
            .padding(.horizontal, isCompactDesktop ? 8 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("已结束的后台任务 \(state.count) 个")
        .accessibilityValue(state.accessibilityValue)
        .accessibilityHint(state.isExpanded ? "收起已结束的任务" : "展开已结束的任务")
        .accessibilityIdentifier(state.accessibilityId)
        .workItemFoldCell(palette: palette)
    }
}

/// Pure button + label content for a folded worker row, without `List` swipe/context modifiers.
struct WorkItemChildRowContent: View {
    let state: WorkItemChildRowViewState
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    let tintsSelection: Bool
    let callbacks: WorkItemFoldCallbacks
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var showsSelection: Bool { state.isSelected && tintsSelection }
    private var lineLimit: Int { dynamicTypeSize.isAccessibilitySize ? 2 : 1 }

    var body: some View {
        Button {
            HCHaptics.light()
            callbacks.onOpenChild(state)
        } label: {
            Group {
                if isCompactDesktop { compactLabel } else { cardLabel }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.accessibilityLabel)
        .accessibilityValue(state.detail ?? "")
        .accessibilityHint(state.accessibilityHint)
        .accessibilityAddTraits(showsSelection ? .isSelected : [])
        .accessibilityIdentifier(state.accessibilityId)
        .hcSessionRowPressPrefetch(callbacks.onPrefetchChild.map { prefetch in
            { @MainActor in prefetch(state) }
        })
    }

    private var toneColor: Color {
        switch state.tone {
        case .accent: return palette.accent
        case .warning: return palette.warning
        case .success: return palette.success
        case .danger: return palette.danger
        case .neutral: return palette.textMuted
        }
    }

    private var titleColor: Color { state.isEnded ? palette.textSecondary : palette.textPrimary }
    private var statusColor: Color { state.isEnded || state.isBusy ? palette.textMuted : toneColor }

    private var selectionBackground: some View {
        RoundedRectangle(cornerRadius: SessionFeedListRowStyle.sidebarSelectionCornerRadius, style: .continuous)
            .fill(showsSelection
                  ? SessionFeedListRowStyle.sidebarSelectionFill(isDark: palette.isDark)
                  : Color.clear)
    }

    private var cardLabel: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            FoldLeadColumn(isCompactDesktop: false) { unreadDot }
            cardContent
        }
        .frame(minHeight: WorkItemFoldMetrics.cardLineHeight)
    }

    @ViewBuilder
    private var unreadDot: some View {
        if state.isUnread {
            Circle().fill(palette.accent).frame(width: 6, height: 6)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 3 }
        } else {
            Color.clear.frame(height: 1)
        }
    }

    private var cardContent: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: state.symbolName)
                .font(.subheadline)
                .foregroundStyle(state.isEnded ? palette.textMuted : toneColor)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let seq = state.seqLabel {
                        Text(seq)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(palette.textMuted)
                    }
                    Text(state.title)
                        .font(.subheadline.weight(state.isUnread ? .semibold : .medium))
                        .foregroundStyle(titleColor)
                        .lineLimit(lineLimit)
                        .truncationMode(.tail)
                    Spacer(minLength: 6)
                    if state.isEnded {
                        Text(state.stageLabel)
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    if let time = state.timeLabel {
                        Text(time)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                }
                if !state.isEnded {
                    (Text(state.stageLabel).font(.footnote.weight(.semibold)).foregroundStyle(statusColor)
                        + Text(state.detail.map { " · \($0)" } ?? "").font(.footnote).foregroundStyle(palette.textSecondary))
                        .lineLimit(lineLimit)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(.vertical, 5)
        .background(selectionBackground.padding(.horizontal, -4))
    }

    private var compactLabel: some View {
        HStack(alignment: .center, spacing: 5) {
            FoldLeadColumn(isCompactDesktop: true) { unreadDot }
            Image(systemName: state.symbolName)
                .font(Font.hc(.micro, weight: .medium))
                .foregroundStyle(state.isEnded ? palette.textMuted : toneColor)
            if let seq = state.seqLabel {
                Text(seq)
                    .font(Font.hc(.caption, weight: .regular).monospacedDigit())
                    .foregroundStyle(palette.textMuted)
            }
            Text(state.title)
                .hcFont(.caption, weight: .regular)
                .foregroundStyle(titleColor)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            if state.isEnded, let time = state.timeLabel {
                Text(time)
                    .font(Font.hc(.micro, weight: .regular).monospacedDigit())
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
            } else {
                Text(state.stageLabel)
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
            }
        }
        .help([state.seqLabel, state.title, state.detail].compactMap { $0 }.joined(separator: " · "))
        .frame(minHeight: 26)
        .padding(.horizontal, 8)
        .background(selectionBackground)
    }
}

/// A folded worker: status icon · #N · title … status word · time, plus the waiting question or
/// the latest summary while the task is unfinished. Tapping opens the worker session.
struct WorkItemChildRow: View {
    let state: WorkItemChildRowViewState
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    let tintsSelection: Bool
    let callbacks: WorkItemFoldCallbacks
    @State private var isConfirmingStop = false

    var body: some View {
        WorkItemChildRowContent(
            state: state,
            palette: palette,
            isCompactDesktop: isCompactDesktop,
            tintsSelection: tintsSelection,
            callbacks: callbacks
        )
        .workItemFoldCell(palette: palette)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if state.canStop {
                Button {
                    isConfirmingStop = true
                } label: {
                    Label(state.isBusy ? "处理中" : "停止", systemImage: "stop.circle.fill")
                }
                .tint(.red)
                .disabled(state.isBusy)
            }
        }
        .contextMenu {
            Button {
                callbacks.onOpenChild(state)
            } label: {
                Label("打开任务会话", systemImage: "bubble.left.and.text.bubble.right")
            }
            if state.canStop {
                Button(role: .destructive) {
                    isConfirmingStop = true
                } label: {
                    Label(state.isBusy ? "处理中…" : "停止任务", systemImage: "stop.circle")
                }
                .disabled(state.isBusy)
            }
            Divider()
            Button {
                callbacks.onOpenQueue()
            } label: {
                Label("查看全部后台任务", systemImage: "square.stack.3d.up")
            }
        }
        .confirmationDialog(
            "停止后台任务「\(state.title)」？",
            isPresented: $isConfirmingStop,
            titleVisibility: .visible
        ) {
            Button("停止任务", role: .destructive) {
                HCHaptics.medium()
                callbacks.onStopChild(state)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将中止该 Worker 会话的执行并标记任务为已停止。")
        }
    }
}
