import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct SidebarWorkItemGroupHeaderRow: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let totalCount: Int
    let runningLabel: String?
    let containsActive: Bool
    let isExpanded: Bool
    let isForceExpanded: Bool
    let isCompactDesktop: Bool
    let onToggle: () -> Void

    var body: some View {
        Button {
            guard !isForceExpanded else { return }
            HCHaptics.selection()
            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                onToggle()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up")
                Text("后台任务")
                Text("\(totalCount)").monospacedDigit()
                if let runningLabel {
                    Circle()
                        .fill(palette.success)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel(Text(runningLabel))
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .hcFont(.micro, weight: .semibold)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .accessibilityHidden(true)
            }
            .hcFont(isCompactDesktop ? .caption : .meta, weight: .medium)
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, isCompactDesktop ? 5 : 9)
            .background(containsActive && !isExpanded ? palette.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isForceExpanded)
        .accessibilityValue(isExpanded ? "已展开" : "已折叠")
    }
}

struct SidebarWorkItemGroupShowMoreRow: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let remaining: Int
    let isCompactDesktop: Bool
    let onShowMore: () -> Void

    var body: some View {
        Button {
            HCHaptics.light()
            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                onShowMore()
            }
        } label: {
            Text("显示更多（\(remaining)）")
                .hcFont(.caption, weight: .medium)
                .foregroundStyle(palette.accent)
                .padding(.leading, 24)
                .padding(.vertical, isCompactDesktop ? 4 : 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct SidebarWorkItemGroupContainerView<SessionRow: View>: View {
    @State private var userExpanded: Bool?
    @State private var visibleLimit = HCWorkItemSidebarGroupPolicy.defaultExpandedLimit
    let group: HCWorkItemSidebarGroup
    let activeSessionId: String?
    let isSearching: Bool
    let runningOnly: Bool
    let isCompactDesktop: Bool
    let isRunning: (SessionInfo) -> Bool
    let sessionRow: (SessionInfo) -> SessionRow

    var body: some View {
        let state = HCWorkItemSidebarGroupPolicy.displayState(
            for: group, activeSessionId: activeSessionId, isSearching: isSearching,
            runningOnly: runningOnly, userExpanded: userExpanded, visibleLimit: visibleLimit,
            isRunning: isRunning
        )
        VStack(alignment: .leading, spacing: 2) {
            SidebarWorkItemGroupHeaderRow(
                totalCount: group.count, runningLabel: state.runningLabel, containsActive: state.containsActive,
                isExpanded: state.isExpanded, isForceExpanded: state.isForceExpanded, isCompactDesktop: isCompactDesktop
            ) {
                userExpanded = !state.isExpanded
            }
            ForEach(state.visibleSessions) { session in
                sessionRow(session).padding(.leading, 12)
            }
            if state.isExpanded && state.hiddenCount > 0 {
                SidebarWorkItemGroupShowMoreRow(remaining: state.hiddenCount, isCompactDesktop: isCompactDesktop) {
                    visibleLimit = state.nextVisibleLimit
                }
            }
        }
        .onChange(of: state.containsActive) { previous, active in
            userExpanded = HCWorkItemSidebarGroupPolicy.expansionAfterSelectionChange(
                userExpanded: userExpanded, previouslyActive: previous, containsActive: active
            )
        }
    }
}
