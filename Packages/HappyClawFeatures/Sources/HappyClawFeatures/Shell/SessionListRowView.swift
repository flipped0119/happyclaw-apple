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
    let callbacks: SessionListRowCallbacks

    #if DEBUG
    @Environment(\.renderProbeScope) private var renderProbeScope
    #endif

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
            && lhs.palette.isDark == rhs.palette.isDark
    }

    var body: some View {
        #if DEBUG
        let _ = RenderProbe.hit(RenderProbe.sessionListRow, scope: renderProbeScope)
        #endif

        Button {
            HCHaptics.light()
            callbacks.onOpen(state)
        } label: {
            HStack(alignment: .center, spacing: isCompactDesktop ? 6 : 8) {
                if state.isUnread {
                    Circle()
                        .fill(palette.accent)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("未读")
                }

                if state.isAutomationRun {
                    Image(systemName: "arrow.2.circlepath")
                        .font(.system(size: isCompactDesktop ? 11 : 12, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                }

                Text(state.title)
                    .font(.system(size: isCompactDesktop ? 13 : 15, weight: state.isUnread ? .semibold : .regular))
                    .foregroundStyle(state.isAutomationRun ? palette.textSecondary : palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let workspaceTag = state.workspaceTag {
                    Text(workspaceTag)
                        .font(.system(size: isCompactDesktop ? 11 : 12))
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                        .layoutPriority(-1)
                }

                Spacer(minLength: 6)

                trailingView
            }
            .frame(minHeight: isCompactDesktop ? 30 : 40)
            .padding(.horizontal, isCompactDesktop ? 8 : 0)
            .padding(.vertical, isCompactDesktop ? 2 : 2)
            .background(
                Group {
                    if isCompactDesktop && state.isSelected {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(palette.accentSoft.opacity(0.65))
                    }
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(state.accessibilityId)
        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        .listRowBackground(state.isSelected ? palette.accentSoft.opacity(0.45) : palette.canvas)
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
                    .font(.system(size: isCompactDesktop ? 11 : 12, weight: .medium))
                    .foregroundStyle(statusColor(status))
                    .lineLimit(1)
            }
        } else if let timeLabel = state.timeLabel {
            Text(timeLabel)
                .font(.system(size: isCompactDesktop ? 11 : 12).monospacedDigit())
                .foregroundStyle(palette.textMuted)
                .lineLimit(1)
        }
    }

    private func statusColor(_ status: SessionRowTrailingStatus) -> Color {
        switch status {
        case .running: return palette.accent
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
    let onToggle: () -> Void

    #if DEBUG
    @Environment(\.renderProbeScope) private var renderProbeScope
    #endif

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
            && lhs.palette.isDark == rhs.palette.isDark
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
                    .font(.system(size: isCompactDesktop ? 11 : 12, weight: .medium))
                    .foregroundStyle(state.failedCount > 0 ? palette.danger : palette.textMuted)
                Text(state.summaryText)
                    .font(.system(size: isCompactDesktop ? 12 : 13))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(state.isExpanded ? "收起" : "显示")
                    .font(.system(size: isCompactDesktop ? 11 : 12, weight: .medium))
                    .foregroundStyle(palette.accent)
            }
            .frame(minHeight: isCompactDesktop ? 28 : 38)
            .padding(.horizontal, isCompactDesktop ? 8 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("automation-group-\(state.bucket.rawValue)")
        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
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
            && lhs.palette.isDark == rhs.palette.isDark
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
