import Foundation
import HappyClawKit

struct WorkspaceIconEditState {
    var revision: UInt64 = 0
    var confirmedRevision: UInt64 = 0
    var inFlightTask: Task<Void, Never>?
    var rollbackServerIcon: String?
    var rollbackIconKnown: Bool?
}

extension AccountSession {
    func captureWorkspaceIconRevisions() -> [String: UInt64] {
        iconEdits.mapValues(\.confirmedRevision)
    }

    /// Reconciles a `/api/groups` refresh against any icon edits that started or confirmed
    /// after `sinceIconRevisions` was captured, preventing stale GETs from overwriting newer icons.
    func reconcileRefreshedWorkspaces(
        _ fetched: [WorkspaceGroup],
        sinceIconRevisions: [String: UInt64]
    ) -> [WorkspaceGroup] {
        let currentByJid = Dictionary(store.workspaces.map { ($0.jid, $0) }, uniquingKeysWith: { _, latest in latest })
        return fetched.map { workspace in
            guard let edit = iconEdits[workspace.jid] else { return workspace }
            let startRev = sinceIconRevisions[workspace.jid] ?? 0
            if edit.inFlightTask != nil {
                if let current = currentByJid[workspace.jid] {
                    return workspace.withIconEmoji(current.iconEmoji, iconEmojiKnown: current.iconEmojiKnown)
                }
                return workspace
            }
            if edit.confirmedRevision > startRev {
                return workspace.withIconEmoji(edit.rollbackServerIcon, iconEmojiKnown: edit.rollbackIconKnown)
            }
            return workspace
        }
    }

    func confirmedWorkspacesSnapshot(from source: [WorkspaceGroup]? = nil) -> [WorkspaceGroup] {
        (source ?? store.workspaces).map { workspace in
            guard let edit = iconEdits[workspace.jid], edit.inFlightTask != nil else {
                return workspace
            }
            return workspace.withIconEmoji(edit.rollbackServerIcon, iconEmojiKnown: edit.rollbackIconKnown)
        }
    }

    func persistConfirmedWorkspaces() {
        let confirmed = confirmedWorkspacesSnapshot()
        store.saveStateCacheIfChanged("workspaces", value: confirmed)
        if store.persistsSessionState {
            store.activeEventRouter.enqueueWorkspacesAndSessionsCommit(workspaces: confirmed, sessions: [])
        }
    }

    @discardableResult
    public func updateWorkspaceIcon(jid: String, iconEmoji: String?) async -> Result<String?, Error> {
        guard !isClosed, taskScope.isActive, !Task.isCancelled else { return .failure(CancellationError()) }
        guard let client = apiClient, let workspace = store.workspaces.first(where: { $0.jid == jid }),
              workspace.readOnly != true else {
            store.showToast("无法修改工作区图标，请检查登录状态和权限")
            return .failure(HappyClawAPIError.unauthorized)
        }

        let epoch = iconEditEpoch
        let userID = store.currentUser?.id
        let normalized = WorkspaceGroup.normalizedIcon(iconEmoji)

        var edit = iconEdits[jid] ?? WorkspaceIconEditState()
        let previousTask = edit.inFlightTask
        if previousTask == nil {
            edit.rollbackServerIcon = workspace.iconEmoji
            edit.rollbackIconKnown = workspace.iconEmojiKnown
        }
        edit.revision &+= 1
        let revision = edit.revision

        func apply(_ icon: String?, known: Bool?) {
            if let index = store.workspaces.firstIndex(where: { $0.jid == jid }) {
                store.workspaces[index] = store.workspaces[index].withIconEmoji(icon, iconEmojiKnown: known)
            }
        }
        func sessionIsCurrent() -> Bool {
            !isClosed && !taskScope.isClosed && client === apiClient
                && store.currentUser?.id == userID && iconEditEpoch == epoch
        }

        // Optimistic update stays transient (in-memory `iconEmojiKnown = true` suppresses legacy local
        // icon without mutating durable `workspaceSidebarPrefs` before server confirmation).
        apply(normalized, known: true)

        var outcome: Result<String?, Error> = .failure(CancellationError())
        let serializedTask = taskScope.spawn { [weak self] in
            if let previousTask {
                await previousTask.value
            }
            guard let self else { return }
            defer {
                if self.iconEditEpoch == epoch, self.iconEdits[jid]?.revision == revision {
                    self.iconEdits[jid]?.inFlightTask = nil
                }
            }
            guard !Task.isCancelled, sessionIsCurrent() else {
                if sessionIsCurrent(), var currentEdit = self.iconEdits[jid], currentEdit.revision == revision {
                    currentEdit.inFlightTask = nil
                    self.iconEdits[jid] = currentEdit
                    apply(currentEdit.rollbackServerIcon, known: currentEdit.rollbackIconKnown)
                }
                outcome = .failure(CancellationError())
                return
            }
            // Coalesce superseded queued edits before issuing a redundant PATCH.
            guard self.iconEdits[jid]?.revision == revision else {
                outcome = .failure(CancellationError())
                return
            }
            do {
                let persisted = try await client.updateWorkspaceIcon(jid: jid, iconEmoji: normalized)
                guard !Task.isCancelled, sessionIsCurrent(), var currentEdit = self.iconEdits[jid] else {
                    outcome = .failure(CancellationError())
                    return
                }
                currentEdit.confirmedRevision = max(currentEdit.confirmedRevision, revision)
                currentEdit.rollbackServerIcon = persisted
                currentEdit.rollbackIconKnown = true
                let isLatest = currentEdit.revision == revision
                if isLatest { currentEdit.inFlightTask = nil }
                self.iconEdits[jid] = currentEdit
                self.workspaceSidebarPrefs.setCustomIcon(nil, for: jid)
                if isLatest {
                    apply(persisted, known: true)
                    self.persistConfirmedWorkspaces()
                    outcome = .success(persisted)
                } else {
                    // A newer edit is queued behind us: persist the confirmed icon while keeping the newer optimistic UI.
                    self.persistConfirmedWorkspaces()
                    outcome = .failure(CancellationError())
                }
            } catch {
                guard sessionIsCurrent(), var currentEdit = self.iconEdits[jid] else {
                    outcome = .failure(error)
                    return
                }
                let isLatest = currentEdit.revision == revision
                if isLatest {
                    currentEdit.inFlightTask = nil
                    self.iconEdits[jid] = currentEdit
                    apply(currentEdit.rollbackServerIcon, known: currentEdit.rollbackIconKnown)
                    if !Task.isCancelled && !(error is CancellationError) {
                        self.store.showToast("工作区图标保存失败，已恢复原图标。请检查权限和服务器版本后重试")
                    }
                }
                outcome = .failure(error)
            }
        }
        edit.inFlightTask = serializedTask
        iconEdits[jid] = edit
        await withTaskCancellationHandler {
            await serializedTask.value
        } onCancel: {
            serializedTask.cancel()
        }
        if Task.isCancelled, sessionIsCurrent(), let currentEdit = iconEdits[jid], currentEdit.revision == revision {
            // If `AccountTaskScope.spawn` dropped the task before entry on cancellation,
            // wait for any earlier edit to settle its rollback baseline and restore it.
            if let previousTask { await previousTask.value }
            if sessionIsCurrent(), var settled = iconEdits[jid], settled.revision == revision {
                settled.inFlightTask = nil
                iconEdits[jid] = settled
                apply(settled.rollbackServerIcon, known: settled.rollbackIconKnown)
            }
        }
        return outcome
    }
}
