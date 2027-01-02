import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Pure styling and structural invariants for the flat `SessionFeedRenderedEntry` rows inside
/// SwiftUI `List` (PM-541 / Alma `7c9b49e7`).
///
/// Keeping row-level styling (insets, separators, selection background) pure and data-driven allows
/// `ForEach(section.entries)` to emit a single concrete `SessionFeedListRow` view type with zero
/// outer `if` / `switch` branches or `.id(...)` modifiers, restoring true UIKit cell laziness.
enum SessionFeedListRowStyle {
    static let sidebarSelectionCornerRadius: CGFloat = 10
    static let sidebarSelectionHorizontalInset: CGFloat = 8

    static func sidebarSelectionFill(isDark: Bool) -> Color {
        isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
    }

    static func insets(
        for entry: SessionFeedRenderedEntry,
        isCompactDesktop: Bool,
        cardVerticalInset: CGFloat,
        isSidebarColumn: Bool = false
    ) -> EdgeInsets {
        switch entry {
        case .row:
            if isCompactDesktop {
                return EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16)
            }
            if isSidebarColumn {
                return EdgeInsets(top: cardVerticalInset, leading: 16, bottom: cardVerticalInset, trailing: 16)
            }
            return EdgeInsets(top: cardVerticalInset, leading: 12, bottom: cardVerticalInset, trailing: 16)
        case .workItem(let line):
            guard isSidebarColumn else { return WorkItemFoldMetrics.cardInsets }
            if case .disclosure = line {
                return EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16)
            }
            // Tree child & ended-toggle rows use zero vertical insets so the 1pt vertical trunk
            // connects continuously from sibling to sibling (FLP-533).
            return EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        case .automationGroup:
            return isCompactDesktop
                ? EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16)
                : EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16)
        }
    }

    static func topSeparator(
        for entry: SessionFeedRenderedEntry,
        isSidebarColumn: Bool = false
    ) -> Visibility {
        if isSidebarColumn { return .hidden }
        switch entry {
        case .row, .automationGroup:
            return .automatic
        case .workItem:
            return .hidden
        }
    }

    static func bottomSeparator(
        for entry: SessionFeedRenderedEntry,
        isSidebarColumn: Bool = false
    ) -> Visibility {
        if isSidebarColumn { return .hidden }
        switch entry {
        case .row(let rowState):
            return rowState.hasWorkItemFold ? .hidden : .automatic
        case .workItem(let line):
            return line.isLastInGroup ? .automatic : .hidden
        case .automationGroup:
            return .automatic
        }
    }

    static func showsSelectedBackground(
        for entry: SessionFeedRenderedEntry,
        hasDetailColumn: Bool
    ) -> Bool {
        guard hasDetailColumn else { return false }
        if case .row(let rowState) = entry {
            return rowState.isSelected
        }
        return false
    }

    /// Collects flat row identifiers across rendered sections and verifies global uniqueness.
    static func flattenedEntryIDs(in sections: [SessionFeedRenderedSection]) -> [String] {
        var ids: [String] = []
        ids.reserveCapacity(sections.reduce(0) { $0 + $1.entries.count })
        for section in sections {
            for entry in section.entries {
                ids.append(entry.id)
            }
        }
        return ids
    }

    /// Returns duplicate IDs (if any) across all entries in `sections`.
    static func duplicateEntryIDs(in sections: [SessionFeedRenderedSection]) -> [String] {
        var seen = Set<String>()
        var duplicates: [String] = []
        for section in sections {
            for entry in section.entries {
                if !seen.insert(entry.id).inserted {
                    duplicates.append(entry.id)
                }
            }
        }
        return duplicates
    }
}

/// Single fixed-type `List` row for every `SessionFeedRenderedEntry` (`.row`, `.workItem`,
/// `.automationGroup`).
///
/// - The inner `SessionFeedRowCell` is `Equatable` and wraps its `switch` inside `HStack(spacing: 0)`,
///   preventing SwiftUI `List` from seeing `_ConditionalContent` and eagerly materializing every row.
/// - Row-level modifiers (`.listRowInsets`, `.listRowSeparator`, `.listRowBackground`,
///   `.swipeActions`, `.contextMenu`, `.confirmationDialog`) stay outside `.equatable()` so UIKit
///   cell chrome and actions always attach reliably.
struct SessionFeedListRow: View {
    let entry: SessionFeedRenderedEntry
    let palette: HappyClawPalette
    let feedRowBackground: Color
    let isCompactDesktop: Bool
    var isSidebarColumn: Bool = false
    let hasDetailColumn: Bool
    let callbacks: SessionListRowCallbacks
    let foldCallbacks: WorkItemFoldCallbacks
    let onToggleAutomationGroup: (String) -> Void
    let prefetchTriggerId: String?
    let onTriggerRowAppear: (String) -> Void

    @State private var isConfirmingStopTask = false

    private var cardVerticalInset: CGFloat {
        HCiPadOnMacChromePolicy.rowStyle(isActive: HCiPadOnMacChromePolicy.isActive).verticalInset
    }

    var body: some View {
        let isSelected = SessionFeedListRowStyle.showsSelectedBackground(
            for: entry,
            hasDetailColumn: hasDetailColumn
        )
        SessionFeedRowCell(
            entry: entry,
            palette: palette,
            isCompactDesktop: isCompactDesktop,
            isSidebarColumn: isSidebarColumn,
            showsSelection: hasDetailColumn,
            callbacks: callbacks,
            foldCallbacks: foldCallbacks,
            onToggleAutomationGroup: onToggleAutomationGroup
        )
        .equatable()
        .listRowInsets(
            SessionFeedListRowStyle.insets(
                for: entry,
                isCompactDesktop: isCompactDesktop,
                cardVerticalInset: cardVerticalInset,
                isSidebarColumn: isSidebarColumn
            )
        )
        .listRowSeparator(
            SessionFeedListRowStyle.topSeparator(for: entry, isSidebarColumn: isSidebarColumn),
            edges: .top
        )
        .listRowSeparator(
            SessionFeedListRowStyle.bottomSeparator(for: entry, isSidebarColumn: isSidebarColumn),
            edges: .bottom
        )
        .listRowSeparatorTint(palette.border.opacity(0.6))
        .listRowBackground(rowBackgroundView(isSelected: isSelected))
        .modifier(
            SessionFeedEntryActions(
                entry: entry,
                callbacks: callbacks,
                foldCallbacks: foldCallbacks,
                isConfirmingStopTask: $isConfirmingStopTask
            )
        )
        .onAppear {
            if case .row(let rowState) = entry, rowState.id == prefetchTriggerId {
                onTriggerRowAppear(rowState.id)
            }
        }
    }

    @ViewBuilder
    private func rowBackgroundView(isSelected: Bool) -> some View {
        if isSidebarColumn {
            if isSelected {
                RoundedRectangle(
                    cornerRadius: SessionFeedListRowStyle.sidebarSelectionCornerRadius,
                    style: .continuous
                )
                .fill(SessionFeedListRowStyle.sidebarSelectionFill(isDark: palette.isDark))
                .padding(.horizontal, SessionFeedListRowStyle.sidebarSelectionHorizontalInset)
                .padding(.vertical, 1)
            } else {
                Color.clear
            }
        } else {
            ZStack {
                feedRowBackground
                if isSelected {
                    palette.accentSoft.opacity(0.45)
                }
            }
        }
    }
}

/// Equatable inner cell whose `body` wraps the entry kind switch inside a concrete `HStack` so
/// SwiftUI `List` treats every `ForEach` element as one statically typed row.
private struct SessionFeedRowCell: View, Equatable {
    let entry: SessionFeedRenderedEntry
    let palette: HappyClawPalette
    let isCompactDesktop: Bool
    let isSidebarColumn: Bool
    let showsSelection: Bool
    let callbacks: SessionListRowCallbacks
    let foldCallbacks: WorkItemFoldCallbacks
    let onToggleAutomationGroup: (String) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entry == rhs.entry
            && lhs.palette == rhs.palette
            && lhs.isCompactDesktop == rhs.isCompactDesktop
            && lhs.isSidebarColumn == rhs.isSidebarColumn
            && lhs.showsSelection == rhs.showsSelection
    }

    var body: some View {
        HStack(spacing: 0) {
            switch entry {
            case .row(let rowState):
                SessionListRowContentView(
                    state: rowState,
                    palette: palette,
                    isCompactDesktop: isCompactDesktop,
                    isSidebarColumn: isSidebarColumn,
                    callbacks: callbacks
                )
            case .workItem(let line):
                WorkItemFoldEntryContentView(
                    state: line,
                    palette: palette,
                    isCompactDesktop: isCompactDesktop,
                    isSidebarColumn: isSidebarColumn,
                    showsSelection: showsSelection,
                    callbacks: foldCallbacks
                )
            case .automationGroup(let groupState):
                AutomationGroupRowContentView(
                    state: groupState,
                    palette: palette,
                    isCompactDesktop: isCompactDesktop
                ) {
                    onToggleAutomationGroup(groupState.id)
                }
            }
        }
    }
}

/// Non-branching swipe, context-menu, and stop-confirmation modifier shared across all
/// `SessionFeedRenderedEntry` variants. Never emits a top-level `if` / `switch` wrapper around
/// `content`, keeping the row view type uniform for `List` laziness.
private struct SessionFeedEntryActions: ViewModifier {
    let entry: SessionFeedRenderedEntry
    let callbacks: SessionListRowCallbacks
    let foldCallbacks: WorkItemFoldCallbacks
    @Binding var isConfirmingStopTask: Bool

    private var stopDialogTitle: String {
        switch entry {
        case .row(let rowState):
            return "停止后台任务「\(rowState.title)」？"
        case .workItem(.child(let child)):
            return "停止后台任务「\(child.title)」？"
        case .workItem(.disclosure), .workItem(.endedToggle), .automationGroup:
            return "停止后台任务？"
        }
    }

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if case .row(let state) = entry {
                    if state.worker != nil {
                        if state.isPinned {
                            Button {
                                callbacks.onTogglePin(state)
                            } label: {
                                Label("取消置顶", systemImage: "pin.slash.fill")
                            }
                            .tint(.orange)
                        }
                    } else {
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
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                switch entry {
                case .row(let state):
                    if let worker = state.worker {
                        let canStop = worker.canStop && worker.itemId != nil && callbacks.onStopWorkItem != nil
                        if canStop {
                            Button {
                                isConfirmingStopTask = true
                            } label: {
                                Label(worker.isBusy ? "处理中" : "停止", systemImage: "stop.circle.fill")
                            }
                            .tint(.red)
                            .disabled(worker.isBusy)
                        }
                    } else {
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
                case .workItem(.child(let child)):
                    if child.canStop {
                        Button {
                            isConfirmingStopTask = true
                        } label: {
                            Label(child.isBusy ? "处理中" : "停止", systemImage: "stop.circle.fill")
                        }
                        .tint(.red)
                        .disabled(child.isBusy)
                    }
                case .workItem(.disclosure), .workItem(.endedToggle), .automationGroup:
                    EmptyView()
                }
            }
            .contextMenu {
                switch entry {
                case .row(let state):
                    if let worker = state.worker {
                        let canStop = worker.canStop && worker.itemId != nil && callbacks.onStopWorkItem != nil
                        if canStop {
                            Button(role: .destructive) {
                                isConfirmingStopTask = true
                            } label: {
                                Label(worker.isBusy ? "处理中…" : "停止任务", systemImage: "stop.circle")
                            }
                            .disabled(worker.isBusy)
                        }
                        if state.isPinned {
                            Button {
                                callbacks.onTogglePin(state)
                            } label: {
                                Label("取消置顶", systemImage: "pin.slash")
                            }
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
                        if let onOpenWorkItemQueue = callbacks.onOpenWorkItemQueue {
                            Divider()
                            Button {
                                onOpenWorkItemQueue()
                            } label: {
                                Label("查看全部后台任务", systemImage: "square.stack.3d.up")
                            }
                        }
                    } else {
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
                        if let onMoveToGroup = callbacks.onMoveToGroup {
                            Menu {
                                ForEach(callbacks.customGroups) { group in
                                    Button {
                                        onMoveToGroup(state, group.id)
                                    } label: {
                                        if state.customGroupId == group.id {
                                            Label(group.name, systemImage: "checkmark")
                                        } else {
                                            Label(group.name, systemImage: "folder")
                                        }
                                    }
                                }
                                if state.customGroupId != nil {
                                    if !callbacks.customGroups.isEmpty { Divider() }
                                    Button {
                                        onMoveToGroup(state, nil)
                                    } label: {
                                        Label("移出分组", systemImage: "folder.badge.minus")
                                    }
                                }
                                if let onCreateGroupAndMove = callbacks.onCreateGroupAndMove {
                                    if !callbacks.customGroups.isEmpty || state.customGroupId != nil { Divider() }
                                    Button {
                                        onCreateGroupAndMove(state)
                                    } label: {
                                        Label("新建分组…", systemImage: "folder.badge.plus")
                                    }
                                }
                            } label: {
                                Label(
                                    state.customGroupName.map { "分组：\($0)" } ?? "移入分组",
                                    systemImage: "folder"
                                )
                            }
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
                        if let onToggleArchive = callbacks.onToggleArchive {
                            Button {
                                onToggleArchive(state)
                            } label: {
                                Label(
                                    state.isArchived ? "取消归档" : "归档",
                                    systemImage: state.isArchived ? "archivebox.fill" : "archivebox"
                                )
                            }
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
                case .workItem(.child(let child)):
                    Button {
                        foldCallbacks.onOpenChild(child)
                    } label: {
                        Label("打开任务会话", systemImage: "bubble.left.and.text.bubble.right")
                    }
                    if child.canStop {
                        Button(role: .destructive) {
                            isConfirmingStopTask = true
                        } label: {
                            Label(child.isBusy ? "处理中…" : "停止任务", systemImage: "stop.circle")
                        }
                        .disabled(child.isBusy)
                    }
                    Divider()
                    Button {
                        foldCallbacks.onOpenQueue()
                    } label: {
                        Label("查看全部后台任务", systemImage: "square.stack.3d.up")
                    }
                case .workItem(.disclosure), .workItem(.endedToggle), .automationGroup:
                    EmptyView()
                }
            }
            .confirmationDialog(
                stopDialogTitle,
                isPresented: $isConfirmingStopTask,
                titleVisibility: .visible
            ) {
                Button("停止任务", role: .destructive) {
                    switch entry {
                    case .row(let state):
                        if let itemId = state.worker?.itemId {
                            HCHaptics.medium()
                            callbacks.onStopWorkItem?(itemId)
                        }
                    case .workItem(.child(let child)):
                        HCHaptics.medium()
                        foldCallbacks.onStopChild(child)
                    case .workItem(.disclosure), .workItem(.endedToggle), .automationGroup:
                        break
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将中止该 Worker 会话的执行并标记任务为已停止。")
            }
    }
}
