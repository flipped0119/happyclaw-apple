import SwiftUI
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
    /// iPhone / iPad: slice of the section card this row draws; `nil` on the Mac sidebar.
    let cardPosition: SessionCardPosition?
    let callbacks: SessionListRowCallbacks

    #if DEBUG
    @Environment(\.renderProbeScope) private var renderProbeScope
    #endif

    init(
        state: SessionRowViewState,
        palette: HappyClawPalette,
        isCompactDesktop: Bool = false,
        cardPosition: SessionCardPosition? = nil,
        callbacks: SessionListRowCallbacks
    ) {
        self.state = state
        self.palette = palette
        self.isCompactDesktop = isCompactDesktop
        self.cardPosition = cardPosition
        self.callbacks = callbacks
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state
            && lhs.isCompactDesktop == rhs.isCompactDesktop
            && lhs.cardPosition == rhs.cardPosition
            && lhs.palette == rhs.palette
    }

    var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(RenderProbe.sessionListRow, scope: renderProbeScope)
        #endif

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
        .listRowInsets(
            isCompactDesktop
                ? EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16)
                : EdgeInsets(top: 11, leading: cardContentInset, bottom: 11, trailing: cardContentInset)
        )
        .listRowSeparator(cardPosition == nil ? .automatic : .hidden)
        .listRowBackground(rowBackgroundView)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                callbacks.onTogglePin(state)
            } label: {
                Label(
                    state.isPinned ? "取消置顶" : "置顶",
                    systemImage: state.isPinned ? "pin.slash.fill" : "pin.fill"
                )
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if state.isActiveOrStopping {
                Button {
                    callbacks.onInterrupt(state)
                } label: {
                    Label(state.isStopping ? "停止中" : "中断", systemImage: "stop.circle.fill")
                }
                .tint(.red)
                .disabled(state.isStopping)
            }
            Button(role: .destructive) {
                callbacks.onDelete(state)
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                callbacks.onRename(state)
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(.indigo)
        }
        .contextMenu {
            if state.isActiveOrStopping {
                Button {
                    callbacks.onInterrupt(state)
                } label: {
                    Label(state.isStopping ? "正在停止…" : "中断当前生成", systemImage: "stop.circle")
                }
                .disabled(state.isStopping)
                Divider()
            }
            Button {
                callbacks.onTogglePin(state)
            } label: {
                Label(state.isPinned ? "取消置顶" : "置顶", systemImage: state.isPinned ? "pin.slash" : "pin")
            }
            Button {
                callbacks.onRename(state)
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            Button {
                callbacks.onToggleUnread(state)
            } label: {
                Label(state.isUnread ? "标为已读" : "标为未读", systemImage: state.isUnread ? "envelope.open" : "envelope.badge")
            }
            if state.workspaceTag != nil {
                Button {
                    callbacks.onOpenWorkspace(state)
                } label: {
                    Label("打开所在工作区", systemImage: "folder")
                }
            }
            if !state.isWorkspaceReadOnly, state.isImBindable, let onBindIm = callbacks.onBindIm {
                Button {
                    onBindIm(state)
                } label: {
                    Label("飞书 / IM 绑定", systemImage: "paperplane")
                }
            }
            Divider()
            Button(role: .destructive) {
                callbacks.onDelete(state)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    /// Keeps a readable slice of the preview in narrow columns (iPad sidebar); the tag truncates instead.
    @ScaledMetric(relativeTo: .subheadline) private var previewMinWidth: CGFloat = 96

    private var cardContentInset: CGFloat {
        cardPosition == nil ? 16 : SessionCardMetrics.outerInset + SessionCardMetrics.contentInset
    }

    @ViewBuilder
    private var rowBackgroundView: some View {
        let fill = state.isSelected
            ? palette.accentSoft.opacity(0.45)
            : (isCompactDesktop ? palette.canvas : palette.groupedCard)
        if let cardPosition {
            SessionCardRowBackground(position: cardPosition, fill: fill, palette: palette)
        } else {
            fill
        }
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
            Text(state.title)
                .hcFont(.section, weight: state.isUnread ? .semibold : .regular)
                .foregroundStyle(state.isAutomationRun ? palette.textSecondary : palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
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
        .help(state.workspaceTag.map { "\(state.title) · \($0)" } ?? state.title)
        .frame(minHeight: 30)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(
            Group {
                if state.isSelected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.accentSoft.opacity(0.65))
                }
            }
        )
        .contentShape(Rectangle())
    }

    /// iPhone / iPad: status dot, title + relative time, preview + workspace tag, live status line.
    private var cardLabel: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            SessionStatusDot(kind: SessionStatusDot.Kind(state: state), palette: palette)
                // 卡片下方的状态行已朗读同一状态，圆点不再重复。
                .accessibilityHidden(state.trailingStatus != nil)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if state.isAutomationRun {
                        Image(systemName: "arrow.2.circlepath")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.textMuted)
                    }
                    Text(state.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(state.isAutomationRun ? palette.textSecondary : palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    if let timeLabel = state.timeLabel {
                        Text(timeLabel)
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                }
                if state.preview != nil || state.workspaceTag != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(state.preview ?? "")
                            .font(.subheadline)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(minWidth: previewMinWidth, alignment: .leading)
                        Spacer(minLength: 8)
                        if let workspaceTag = state.workspaceTag {
                            Text(workspaceTag)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.surface.opacity(palette.isDark ? 1 : 0.9)))
                                .overlay(Capsule().strokeBorder(palette.border.opacity(0.6), lineWidth: 0.5))
                                .layoutPriority(1)
                        }
                    }
                }
                if let status = state.trailingStatus {
                    Text(status.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(statusColor(status))
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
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
        switch status {
        case .running: return isCompactDesktop ? palette.accent : palette.warning
        case .stopping, .waitingAnswer, .usageLimitWait: return palette.warning
        case .failed: return palette.danger
        }
    }
}

/// Collapsed/expanded automation run shelf row inside a time section (#121 Plan A v2).
struct AutomationGroupRowView: View, Equatable {
    let state: AutomationGroupViewState
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    let cardPosition: SessionCardPosition?
    let onToggle: () -> Void

    #if DEBUG
    @Environment(\.renderProbeScope) private var renderProbeScope
    #endif

    init(
        state: AutomationGroupViewState,
        palette: HappyClawPalette,
        isCompactDesktop: Bool = false,
        cardPosition: SessionCardPosition? = nil,
        onToggle: @escaping () -> Void
    ) {
        self.state = state
        self.palette = palette
        self.isCompactDesktop = isCompactDesktop
        self.cardPosition = cardPosition
        self.onToggle = onToggle
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state == rhs.state
            && lhs.isCompactDesktop == rhs.isCompactDesktop
            && lhs.cardPosition == rhs.cardPosition
            && lhs.palette == rhs.palette
    }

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
            .frame(minHeight: isCompactDesktop ? 28 : 40)
            .padding(.horizontal, isCompactDesktop ? 8 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("automation-group-\(state.bucket.rawValue)")
        .listRowInsets(
            isCompactDesktop
                ? EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16)
                : EdgeInsets(top: 6, leading: inset, bottom: 6, trailing: inset)
        )
        .listRowSeparator(cardPosition == nil ? .automatic : .hidden)
        .listRowBackground(background)
    }

    private var inset: CGFloat {
        cardPosition == nil ? 16 : SessionCardMetrics.outerInset + SessionCardMetrics.contentInset
    }

    @ViewBuilder
    private var background: some View {
        if let cardPosition {
            SessionCardRowBackground(position: cardPosition, fill: palette.groupedCard, palette: palette)
        } else {
            palette.canvas
        }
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

/// Leading dot on iPhone / iPad rows: green finished-unread, orange ring running, red failed,
/// orange waiting, gray idle.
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
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 9

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .overlay {
                if kind == .running {
                    Circle()
                        .strokeBorder(color.opacity(0.35), lineWidth: 2.5)
                        .frame(width: size + 7, height: size + 7)
                }
            }
            .frame(width: size + 7, height: size + 7)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + size * 0.45 }
            .accessibilityHidden(kind.accessibilityLabel == nil)
            .accessibilityLabel(kind.accessibilityLabel ?? "")
    }

    private var color: Color {
        switch kind {
        case .idle: return palette.textMuted.opacity(0.45)
        case .unreadDone: return palette.success
        case .running, .waiting: return palette.warning
        case .failed: return palette.danger
        }
    }
}
