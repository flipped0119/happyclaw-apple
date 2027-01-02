import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Action closures passed to minimal conversation rows without participating in `Equatable` diffing.
struct SessionListRowCallbacks {
    let onOpen: (SessionRowViewState) -> Void
    let onTogglePin: (SessionRowViewState) -> Void
    let onRename: (SessionRowViewState) -> Void
    let onToggleUnread: (SessionRowViewState) -> Void
    let onOpenWorkspace: (SessionRowViewState) -> Void
    let onInterrupt: (SessionRowViewState) -> Void
    let onDelete: (SessionRowViewState) -> Void
    var onBindIm: ((SessionRowViewState) -> Void)? = nil
    /// Stops the task of a worker row (work item id), after the row confirmed.
    var onStopWorkItem: ((String) -> Void)? = nil
    var onOpenWorkItemQueue: (() -> Void)? = nil
    /// Non-blocking touch-down prefetch hook triggered while the finger rests on the row.
    var onPressPrefetch: (@MainActor (SessionRowViewState) -> Void)? = nil
    /// Available custom sidebar groups for one-step single-slot transitions.
    var customGroups: [HCSidebarCustomGroup] = []
    /// Moves the session into a custom group (`groupId`) or removes it (`nil`).
    var onMoveToGroup: ((SessionRowViewState, String?) -> Void)? = nil
    /// Opens the new-group prompt to create a custom group and move this session in one step.
    var onCreateGroupAndMove: ((SessionRowViewState) -> Void)? = nil
    /// Toggles local archive state for a session (moving it to/from the trailing "已归档" section).
    var onToggleArchive: ((SessionRowViewState) -> Void)? = nil
    /// Toggles inline background-subtask fold expansion from a parent row's trailing `• N` badge.
    var onToggleWorkItemFold: ((String) -> Void)? = nil
}

/// Pure content of a conversation row (button + label + touch-down prefetch) without `List` cell
/// modifiers, used inside `SessionFeedListRow`'s `.equatable()` cell so `List` stays lazy.
struct SessionListRowContentView: View {
    let state: SessionRowViewState
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    var isSidebarColumn: Bool = false
    let callbacks: SessionListRowCallbacks

    #if DEBUG
    @Environment(\.renderProbeScope) private var renderProbeScope
    #endif

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var rowStyle: HCiPadOnMacChromePolicy.RowStyle {
        HCiPadOnMacChromePolicy.rowStyle(isActive: HCiPadOnMacChromePolicy.isActive)
    }

    private var pillStatus: SessionRowTrailingStatus? {
        rowStyle.statusReplacesTime ? nil : state.trailingStatus
    }

    var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(RenderProbe.sessionListRow, scope: renderProbeScope)
        #endif

        if isSidebarColumn && !isCompactDesktop {
            sidebarRowContent
        } else {
            Button {
                HCHaptics.light()
                callbacks.onOpen(state)
            } label: {
                if isCompactDesktop {
                    compactLabel
                } else {
                    cardLabel
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(state.accessibilityId)
            .hcSessionRowPressPrefetch(callbacks.onPressPrefetch.map { prefetch in
                { @MainActor in prefetch(state) }
            })
        }
    }

    /// Minimalist single-line expanded sidebar row (FLP-498 / FLP-533): clean title + generous
    /// breathing room, with restrained monochrome neutral count capsules and status labels
    /// (reserving subtle semantic color strictly for genuine waiting/approval or failure states).
    private var sidebarRowContent: some View {
        let dot = SessionStatusDot.Kind(state: state)
        return HStack(alignment: .center, spacing: 8) {
            Button {
                HCHaptics.light()
                callbacks.onOpen(state)
            } label: {
                HStack(alignment: .center, spacing: 7) {
                    if dot.isVisible {
                        SessionStatusDot(kind: dot, palette: palette, monochromeRestrained: true)
                            .accessibilityHidden(true)
                    }
                    if state.isAutomationRun {
                        Image(systemName: "arrow.2.circlepath")
                            .hcFont(.micro, weight: .medium)
                            .foregroundStyle(palette.textMuted)
                            .accessibilityLabel("自动化运行")
                    }
                    if state.isArchived {
                        Image(systemName: "archivebox")
                            .hcFont(.micro, weight: .medium)
                            .foregroundStyle(palette.textMuted)
                            .accessibilityLabel("已归档")
                    }
                    if state.workItemTag != nil {
                        Image(systemName: "square.stack.3d.up")
                            .hcFont(.micro, weight: .medium)
                            .foregroundStyle(palette.textMuted)
                            .accessibilityHidden(true)
                    }
                    Text(state.title)
                        .font(.subheadline.weight(
                            state.isSelected || state.isUnread
                                ? .semibold
                                : (state.workItemFoldBadge != nil ? .medium : .regular)
                        ))
                        .foregroundStyle(state.isAutomationRun ? palette.textSecondary : palette.textPrimary)
                        .lineLimit(SessionRowTypography.titleLineLimit(dynamicTypeSize))
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if state.workItemFoldBadge == nil {
                        if let status = state.trailingStatus {
                            Text(status.label)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(sidebarTrailingStatusColor(status))
                                .lineLimit(1)
                                .layoutPriority(1)
                        } else if let timeLabel = state.timeLabel {
                            Text(timeLabel)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(state.isUnread ? palette.textSecondary : palette.textMuted)
                                .lineLimit(1)
                                .layoutPriority(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(state.accessibilityId)
            .accessibilityValue(state.isUnread ? "未读" : "")
            .hcSessionRowPressPrefetch(callbacks.onPressPrefetch.map { prefetch in
                { @MainActor in prefetch(state) }
            })

            if let badge = state.workItemFoldBadge {
                Button {
                    HCHaptics.selection()
                    callbacks.onToggleWorkItemFold?(state.id)
                } label: {
                    HStack(spacing: 4) {
                        if HCSidebarBadgeStylePolicy.showsWorkItemBadgeDot(for: badge.tone) {
                            Circle()
                                .fill(sidebarIndicatorColor(HCSidebarBadgeStylePolicy.workItemBadgeDotTint(for: badge.tone)))
                                .frame(width: 5, height: 5)
                                .accessibilityHidden(true)
                        }
                        Text("\(badge.total)")
                            .font(.caption2.weight(.medium).monospacedDigit())
                            .foregroundStyle(badge.tone == .needsYou ? palette.textPrimary.opacity(0.88) : palette.textSecondary)
                        if badge.isExpanded {
                            Image(systemName: "chevron.down")
                                .hcScaledFont(size: 8, weight: .semibold)
                                .foregroundStyle(palette.textMuted)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(
                            palette.isDark
                                ? Color.white.opacity(badge.isExpanded ? 0.14 : 0.08)
                                : Color.black.opacity(badge.isExpanded ? 0.09 : 0.05)
                        )
                    )
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .layoutPriority(2)
                .accessibilityLabel(badge.accessibilityLabel)
                .accessibilityValue(badge.isExpanded ? "已展开" : "已收起")
                .accessibilityHint(badge.isExpanded ? "收起后台任务" : "展开后台任务")
                .accessibilityIdentifier("work-item-fold-\(state.id)")
            }
        }
    }

    private func sidebarIndicatorColor(_ tint: HCSidebarBadgeStylePolicy.IndicatorTint) -> Color {
        switch tint {
        case .monochromeMuted: return palette.textSecondary
        case .monochromePrimary: return palette.textPrimary.opacity(0.65)
        case .semanticWarning: return palette.warning.opacity(0.85)
        case .semanticDanger: return palette.danger.opacity(0.82)
        }
    }

    private func sidebarTrailingStatusColor(_ status: SessionRowTrailingStatus) -> Color {
        sidebarIndicatorColor(HCSidebarBadgeStylePolicy.trailingStatusTint(for: status))
    }

    /// Mac sidebar: the dense single line.
    private var compactLabel: some View {
        HStack(alignment: .center, spacing: 6) {
            if state.isUnread {
                Circle()
                    .fill(palette.accent)
                    .frame(width: 6, height: 6)
                    .accessibilityLabel("未读")
            }
            if state.isAutomationRun {
                Image(systemName: "arrow.2.circlepath")
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(palette.textMuted)
            }
            if state.isArchived {
                Image(systemName: "archivebox")
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(palette.textMuted)
                    .accessibilityLabel("已归档")
            }
            if state.workItemTag != nil {
                Image(systemName: "square.stack.3d.up")
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(palette.textMuted)
                    .accessibilityHidden(true)
            }
            Text(state.title)
                .hcFont(.section, weight: state.isUnread ? .semibold : .regular)
                .foregroundStyle(state.isAutomationRun ? palette.textSecondary : palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            if let workItemLead = state.workItemLead {
                Text(workItemLead)
                    .hcFont(.micro, weight: .medium)
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // Below the title, so a narrow sidebar shortens the tag before the title.
                    .layoutPriority(-0.5)
            }
            if let workspaceTag = state.workspaceTag,
               HCSessionRowTagPolicy.showsInlineWorkspaceTag(isCompactDesktop: isCompactDesktop) {
                Text(workspaceTag)
                    .hcFont(.micro, weight: .regular)
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 6)
            trailingView
        }
        .help([state.title, state.workItemLead, state.workspaceTag].compactMap { $0 }.joined(separator: " · "))
        .frame(minHeight: 30)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background {
            if state.isSelected {
                // Neutral selection like the system sidebar; the accent stays for unread and status.
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(HCPlatform.isMac
                          ? palette.textPrimary.opacity(palette.isDark ? 0.12 : 0.08)
                          : palette.accentSoft.opacity(0.65))
            }
        }
        .contentShape(Rectangle())
    }

    /// iPhone / iPad inbox row, two lines like Messages / Telegram:
    /// 1. indicator · title · time (or the live status in its semantic colour)
    /// 2. workspace tag (hashed colour) · plain-text preview
    @ViewBuilder
    private var cardLabel: some View {
        let dot = SessionStatusDot.Kind(state: state)
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if dot.isVisible {
                    SessionStatusDot(kind: dot, palette: palette)
                        .accessibilityHidden(true)
                }
                if state.isAutomationRun {
                    Image(systemName: "arrow.2.circlepath")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.textMuted)
                        .accessibilityLabel("自动化运行")
                }
                if state.isArchived {
                    Image(systemName: "archivebox")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.textMuted)
                        .accessibilityLabel("已归档")
                }
                if state.workItemTag != nil {
                    Image(systemName: "square.stack.3d.up")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.textMuted)
                        .accessibilityHidden(true)
                }
                Text(state.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(state.isAutomationRun ? palette.textSecondary : palette.textPrimary)
                    .lineLimit(SessionRowTypography.titleLineLimit(dynamicTypeSize))
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if rowStyle.statusReplacesTime, let status = state.trailingStatus {
                    // The time slot carried the unread accent; keep the cue as a leading dot.
                    if state.isUnread {
                        Circle().fill(palette.accent).frame(width: 6, height: 6)
                            // Centre the dot on the footnote x-height instead of resting on the baseline.
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 3 }
                    }
                    Text(status.label)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(statusColor(status))
                        .lineLimit(1)
                        .layoutPriority(1)
                } else if let timeLabel = state.timeLabel {
                    Text(timeLabel)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(state.isUnread ? palette.accent : palette.textMuted)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            let hasSecondLine = state.workspaceTag != nil || secondLinePreview?.isEmpty == false
            if dynamicTypeSize >= .xxLarge {
                if hasSecondLine { secondLine }
                if let status = pillStatus { statusPill(status) }
            } else if hasSecondLine || pillStatus != nil {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if hasSecondLine { secondLine }
                    Spacer(minLength: 0)
                    if let status = pillStatus {
                        statusPill(status).layoutPriority(1)
                    }
                }
            }
        }
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        // Titles are always semibold now, so unread is also spoken, not only shown by the dot.
        .accessibilityValue(state.isUnread ? "未读" : "")
    }

    private func statusPill(_ status: SessionRowTrailingStatus) -> some View {
        Text(status.label)
            .font(.caption2.weight(.medium))
            .foregroundStyle(statusColor(status).opacity(0.86))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(
                    palette.isDark
                        ? Color.white.opacity(0.06)
                        : Color.black.opacity(0.04)
                )
            )
    }

    /// `工作区 · 预览` as one Text so the separator hugs the tag: workspace names stay quiet
    /// neutral graphite (`textSecondary`) to eliminate rainbow noise across rows.
    private var secondLine: some View {
        Text(SessionRowSecondLine.attributed(
            tag: state.workspaceTag,
            preview: secondLinePreview,
            tagColor: palette.textSecondary,
            separatorColor: palette.textMuted,
            previewColor: palette.textMuted
        ))
        .font(.subheadline)
        .lineLimit(SessionRowTypography.titleLineLimit(dynamicTypeSize))
        .truncationMode(.tail)
        .accessibilityLabel(SessionRowSecondLine.accessibilityLabel(tag: state.workspaceTag, preview: secondLinePreview))
    }

    /// The preview, led by "#12 后台任务" (and why it waits on you) on a worker row outside a fold.
    private var secondLinePreview: String? {
        guard let tag = state.workItemLead else { return state.preview }
        guard let preview = state.preview, !preview.isEmpty else { return tag }
        return "\(tag) · \(preview)"
    }

    @ViewBuilder
    private var trailingView: some View {
        if let status = state.trailingStatus {
            HStack(spacing: 4) {
                if status == .running {
                    Circle()
                        .fill(palette.accent)
                        .frame(width: 6, height: 6)
                }
                Text(status.label)
                    .hcFont(isCompactDesktop ? .micro : .caption, weight: .medium)
                    .foregroundStyle(statusColor(status))
                    .lineLimit(1)
            }
        } else if let timeLabel = state.timeLabel {
            Text(timeLabel)
                .font(Font.hc(isCompactDesktop ? .micro : .caption, weight: .regular).monospacedDigit())
                .foregroundStyle(palette.textMuted)
                .lineLimit(1)
        }
    }

    private func statusColor(_ status: SessionRowTrailingStatus) -> Color {
        palette.status(SessionStatusDot.Kind.runStatus(for: status))
    }
}

/// Minimal single-line conversation row (#121 Plan A v2 & #50 render budget).
///
/// Pure value input (`Equatable` on `state` only): never reads `AppStore`, never parses dates or
/// Markdown, and never renders heavy avatars or bordered capsules so scrolling stays within the
/// 120 Hz frame budget.
struct SessionListRowView: View, Equatable {
    let state: SessionRowViewState
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    let callbacks: SessionListRowCallbacks
    @State private var isConfirmingStopTask = false

    init(
        state: SessionRowViewState,
        palette: HappyClawPalette,
        isCompactDesktop: Bool = false,
        callbacks: SessionListRowCallbacks
    ) {
        self.state = state
        self.palette = palette
        self.isCompactDesktop = isCompactDesktop
        self.callbacks = callbacks
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state
            && lhs.isCompactDesktop == rhs.isCompactDesktop
            && lhs.palette == rhs.palette
    }

    private var rowStyle: HCiPadOnMacChromePolicy.RowStyle {
        HCiPadOnMacChromePolicy.rowStyle(isActive: HCiPadOnMacChromePolicy.isActive)
    }

    private var rowBackground: Color {
        if state.isSelected { return palette.accentSoft.opacity(0.45) }
        return palette.canvas
    }

    var body: some View {
        SessionListRowContentView(
            state: state,
            palette: palette,
            isCompactDesktop: isCompactDesktop,
            callbacks: callbacks
        )
        .listRowInsets(
            isCompactDesktop
                ? EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16)
                : EdgeInsets(top: rowStyle.verticalInset, leading: 12, bottom: rowStyle.verticalInset, trailing: 16)
        )
        .listRowSeparatorTint(palette.border.opacity(0.6))
        .listRowBackground(rowBackground)
        .modifier(SessionRowActions(state: state, callbacks: callbacks, isConfirmingStopTask: $isConfirmingStopTask))
    }
}

/// Pure content of a collapsed/expanded automation run shelf row without `List` cell modifiers.
struct AutomationGroupRowContentView: View {
    let state: AutomationGroupViewState
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    let onToggle: () -> Void

    #if DEBUG
    @Environment(\.renderProbeScope) private var renderProbeScope
    #endif

    var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(RenderProbe.sessionAutomationGroupRow, scope: renderProbeScope)
        #endif

        Button {
            HCHaptics.selection()
            onToggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.2.circlepath")
                    .hcFont(isCompactDesktop ? .micro : .caption, weight: .medium)
                    .foregroundStyle(state.failedCount > 0 ? palette.danger : palette.textMuted)
                Text(state.summaryText)
                    .hcFont(isCompactDesktop ? .caption : .section, weight: .regular)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(state.isExpanded ? "收起" : "显示")
                    .hcFont(isCompactDesktop ? .micro : .caption, weight: .medium)
                    .foregroundStyle(palette.accent)
            }
            .font(isCompactDesktop ? nil : .subheadline)
            .frame(minHeight: isCompactDesktop ? 28 : 44)
            .padding(.horizontal, isCompactDesktop ? 8 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("automation-group-\(state.bucket.rawValue)")
    }
}

/// Collapsed/expanded automation run shelf row inside a time section (#121 Plan A v2).
struct AutomationGroupRowView: View, Equatable {
    let state: AutomationGroupViewState
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    let onToggle: () -> Void

    init(
        state: AutomationGroupViewState,
        palette: HappyClawPalette,
        isCompactDesktop: Bool = false,
        onToggle: @escaping () -> Void
    ) {
        self.state = state
        self.palette = palette
        self.isCompactDesktop = isCompactDesktop
        self.onToggle = onToggle
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state
            && lhs.isCompactDesktop == rhs.isCompactDesktop
            && lhs.palette == rhs.palette
    }

    var body: some View {
        AutomationGroupRowContentView(
            state: state,
            palette: palette,
            isCompactDesktop: isCompactDesktop,
            onToggle: onToggle
        )
        .listRowInsets(
            isCompactDesktop
                ? EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16)
                : EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16)
        )
        .listRowSeparatorTint(palette.border.opacity(0.6))
        .listRowBackground(palette.canvas)
    }
}

/// Three-state footer under the conversation list: loading, failed with retry, or exhausted count.
struct SessionFeedFooterView: View, Equatable {
    let loadState: SessionFeedLoadState
    let conversationCount: Int
    let hasUnloaded: Bool
    let palette: HappyClawPalette
    let onRetry: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.loadState == rhs.loadState
            && lhs.conversationCount == rhs.conversationCount
            && lhs.hasUnloaded == rhs.hasUnloaded
            && lhs.palette == rhs.palette
    }

    var body: some View {
        switch loadState {
        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在加载更多对话…")
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
            }
            .frame(maxWidth: .infinity, minHeight: 40)
            .accessibilityIdentifier("chat-list-loading-footer")
        case .failed(let message):
            VStack(spacing: 6) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(palette.danger)
                    .multilineTextAlignment(.center)
                Button("重试") {
                    HCHaptics.light()
                    onRetry()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.accent)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("chat-list-retry-button")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .accessibilityIdentifier("chat-list-failed-footer")
        case .exhausted:
            Text(hasUnloaded ? "已加载 \(conversationCount)+ 个对话" : "共 \(conversationCount) 个对话")
                .font(.caption)
                .foregroundStyle(palette.textMuted)
                .frame(maxWidth: .infinity, minHeight: 36)
                .accessibilityIdentifier("chat-list-exhausted-footer")
        case .idle:
            EmptyView()
        }
    }
}

/// Leading dot on iPhone / iPad rows, coloured by the semantic run-status tokens: accent ring
/// running, warning waiting, danger failed, success finished-unread.
struct SessionStatusDot: View {
    enum Kind: Equatable {
        case idle, unreadDone, running, waiting, failed

        init(state: SessionRowViewState) {
            switch SessionStatusFilter.category(status: state.trailingStatus, isUnread: state.isUnread) {
            case .running?: self = .running
            case .waiting?: self = .waiting
            case .failed?: self = .failed
            case .unreadDone?: self = .unreadDone
            case .all?, nil: self = .idle
            }
        }

        var isVisible: Bool { self != .idle }

        var runStatus: HappyClawRunStatus? {
            switch self {
            case .idle: return nil
            case .unreadDone: return .done
            case .running: return .running
            case .waiting: return .waiting
            case .failed: return .failed
            }
        }

        static func runStatus(for status: SessionRowTrailingStatus) -> HappyClawRunStatus {
            switch status {
            case .running, .stopping: return .running
            case .waitingAnswer, .usageLimitWait: return .waiting
            case .failed: return .failed
            }
        }

        var accessibilityLabel: String? {
            switch self {
            case .idle: return nil
            case .unreadDone: return "未读"
            case .running: return "运行中"
            case .waiting: return "等待中"
            case .failed: return "出错"
            }
        }
    }

    let kind: Kind
    let palette: HappyClawPalette
    var monochromeRestrained: Bool = false
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 6

    var body: some View {
        Circle()
            .fill(color.opacity(0.85))
            .frame(width: size, height: size)
            .overlay {
                if kind == .running && !monochromeRestrained {
                    Circle()
                        .strokeBorder(color.opacity(0.28), lineWidth: 1.25)
                        .frame(width: size + 2.5, height: size + 2.5)
                }
            }
            .frame(width: size + 3, height: size + 3)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + size * 0.45 }
            .accessibilityHidden(kind.accessibilityLabel == nil)
            .accessibilityLabel(kind.accessibilityLabel ?? "")
    }

    private var color: Color {
        if monochromeRestrained {
            switch kind {
            case .idle: return .clear
            case .waiting: return palette.warning
            case .failed: return palette.danger
            case .running: return palette.textSecondary
            case .unreadDone: return palette.textPrimary.opacity(0.55)
            }
        }
        guard let status = kind.runStatus else { return .clear }
        return palette.status(status)
    }
}

/// Accessibility sizes let the title wrap to two lines instead of collapsing to "主对话 · …".
enum SessionRowTypography {
    static func titleLineLimit(_ size: DynamicTypeSize) -> Int {
        size.isAccessibilitySize ? 2 : 1
    }
}

/// Second line of an inbox row: `工作区 · 预览`.
enum SessionRowSecondLine {
    /// Longer workspace names are cut so the preview keeps most of the line.
    static let tagCharacterLimit = 10

    static func tag(_ name: String) -> String {
        name.count > tagCharacterLimit ? String(name.prefix(tagCharacterLimit - 1)) + "…" : name
    }

    static func plainText(tag: String?, preview: String?) -> String {
        [tag.map(Self.tag), preview].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
    }

    static func accessibilityLabel(tag: String?, preview: String?) -> String {
        [tag.map { "工作区：\($0)" }, preview].compactMap { $0 }.joined(separator: "，")
    }

    static func attributed(
        tag: String?, preview: String?, tagColor: Color, separatorColor: Color, previewColor: Color
    ) -> AttributedString {
        var out = AttributedString()
        if let tag, !tag.isEmpty {
            var t = AttributedString(Self.tag(tag))
            t.foregroundColor = tagColor
            t.font = .subheadline.weight(.medium)
            out += t
        }
        if let preview, !preview.isEmpty {
            if !out.characters.isEmpty {
                var sep = AttributedString(" · ")
                sep.foregroundColor = separatorColor
                out += sep
            }
            var p = AttributedString(preview)
            p.foregroundColor = previewColor
            out += p
        }
        return out
    }
}
