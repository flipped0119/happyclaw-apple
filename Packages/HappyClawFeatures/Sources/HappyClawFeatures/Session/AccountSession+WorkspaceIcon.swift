import Foundation
import HappyClawKit

struct WorkspaceIconEditState {
    var revision: UInt64 = 0
    var confirmedRevision: UInt64 = 0
    var activeRevisions: Set<UInt64> = []
    var rollbackServerIcon: String?
    var rollbackIconKnown: Bool?
}

extension AccountSession {
    private func persistedWorkspacesForCache() -> [WorkspaceGroup] {
        store.workspaces.map { workspace in
            guard let edit = iconEdits[workspace.jid], !edit.activeRevisions.isEmpty else {
                return workspace
            }
            return workspace.withIconEmoji(edit.rollbackServerIcon, iconEmojiKnown: edit.rollbackIconKnown)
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

        var edit = iconEdits[jid] ?? WorkspaceIconEditState()
        if edit.activeRevisions.isEmpty {
            edit.rollbackServerIcon = workspace.iconEmoji
            edit.rollbackIconKnown = workspace.iconEmojiKnown
        }
        edit.revision &+= 1
        let revision = edit.revision
        edit.activeRevisions.insert(revision)
        iconEdits[jid] = edit
        let normalized = WorkspaceGroup.normalizedIcon(iconEmoji)
        let userID = store.currentUser?.id

        // Re-read the current row after every suspension to preserve unrelated edits and ordering.
        func apply(_ icon: String?, known: Bool?) {
            if let index = store.workspaces.firstIndex(where: { $0.jid == jid }) {
                store.workspaces[index] = store.workspaces[index].withIconEmoji(icon, iconEmojiKnown: known)
            }
        }
        func sessionIsCurrent() -> Bool {
            !isClosed && taskScope.isActive && client === apiClient
                && store.currentUser?.id == userID
        }
        defer {
            if sessionIsCurrent() {
                iconEdits[jid]?.activeRevisions.remove(revision)
            }
        }

        // Optimistic update stays transient (in-memory `iconEmojiKnown = true` suppresses any legacy
        // local icon without mutating durable `workspaceSidebarPrefs` before server confirmation).
        apply(normalized, known: true)
        do {
            let persisted = try await client.updateWorkspaceIcon(jid: jid, iconEmoji: normalized)
            guard sessionIsCurrent(), var currentEdit = iconEdits[jid] else {
                return .failure(CancellationError())
            }
            currentEdit.activeRevisions.remove(revision)
            let isLatestStarted = currentEdit.revision == revision
            let hasNewerInFlight = currentEdit.activeRevisions.contains { $0 > revision }

            if revision > currentEdit.confirmedRevision {
                currentEdit.confirmedRevision = revision
                currentEdit.rollbackServerIcon = persisted
                currentEdit.rollbackIconKnown = true
                iconEdits[jid] = currentEdit
                workspaceSidebarPrefs.setCustomIcon(nil, for: jid)
                if !hasNewerInFlight {
                    apply(persisted, known: true)
                    store.saveStateCacheIfChanged("workspaces", value: persistedWorkspacesForCache())
                }
            } else {
                iconEdits[jid] = currentEdit
            }
            return isLatestStarted ? .success(persisted) : .failure(CancellationError())
        } catch {
            guard sessionIsCurrent(), var currentEdit = iconEdits[jid] else { return .failure(error) }
            currentEdit.activeRevisions.remove(revision)
            iconEdits[jid] = currentEdit
            guard currentEdit.revision == revision else { return .failure(error) }
            apply(currentEdit.rollbackServerIcon, known: currentEdit.rollbackIconKnown)
            if currentEdit.confirmedRevision > 0 {
                store.saveStateCacheIfChanged("workspaces", value: persistedWorkspacesForCache())
            }
            if !Task.isCancelled && !(error is CancellationError) {
                store.showToast("工作区图标保存失败，已恢复原图标。请检查权限和服务器版本后重试")
            }
            return .failure(error)
        }
    }
}
