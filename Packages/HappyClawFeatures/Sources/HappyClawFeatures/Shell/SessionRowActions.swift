import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

/// Swipe and context actions of a conversation row. A worker row shown outside a fold (orphan,
/// search, status filter) offers what its folded line offers — stop the task after confirming,
/// see all background tasks — instead of pin / rename / delete / interrupt, which do not fit a
/// worker (pinning one has no effect once it folds; stopping the task, not the reply, is the
/// worker's stop).
struct SessionRowActions: ViewModifier {
    let state: SessionRowViewState
    let callbacks: SessionListRowCallbacks
    @Binding var isConfirmingStopTask: Bool

    func body(content: Content) -> some View {
        let worker = state.worker
        let canStopWorker = worker.map { $0.canStop && $0.itemId != nil && callbacks.onStopWorkItem != nil } ?? false
        content
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if worker != nil {
                    // A worker pinned before it was folded can still be unpinned; none is pinned anew.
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
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if let worker {
                    if canStopWorker {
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
            }
            .contextMenu {
                if let worker {
                    if canStopWorker {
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
            }
            .confirmationDialog(
                "停止后台任务「\(state.title)」？",
                isPresented: $isConfirmingStopTask,
                titleVisibility: .visible
            ) {
                Button("停止任务", role: .destructive) {
                    if let itemId = state.worker?.itemId {
                        HCHaptics.medium()
                        callbacks.onStopWorkItem?(itemId)
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将中止该 Worker 会话的执行并标记任务为已停止。")
            }
    }
}
