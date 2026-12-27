import Foundation
import HappyClawKit

struct WorkspaceIconEditState {
    var revision: UInt64 = 0
    var inFlight = false
    var rollbackServerIcon: String?
    var rollbackLegacyIcon: String?
}

extension AccountSession {
    @discardableResult
    public func updateWorkspaceIcon(jid: String, iconEmoji: String?) async -> Result<String?, Error> {
        guard !isClosed, taskScope.isActive, !Task.isCancelled else { return .failure(CancellationError()) }
        guard let client = apiClient, let workspace = store.workspaces.first(where: { $0.jid == jid }),
              workspace.readOnly != true else {
            store.showToast("无法修改工作区图标，请检查登录状态和权限")
            return .failure(HappyClawAPIError.unauthorized)
        }

        var edit = iconEdits[jid] ?? WorkspaceIconEditState()
        if !edit.inFlight {
            edit.rollbackServerIcon = workspace.iconEmoji
            edit.rollbackLegacyIcon = workspaceSidebarPrefs.customIcon(for: jid)
        }
        edit.revision &+= 1
        edit.inFlight = true
        iconEdits[jid] = edit
        let revision = edit.revision
        let normalized = WorkspaceGroup.normalizedIcon(iconEmoji)
        let userID = store.currentUser?.id

        // Re-read the current row after every suspension to preserve unrelated edits and ordering.
        func apply(_ icon: String?) {
            if let index = store.workspaces.firstIndex(where: { $0.jid == jid }) {
                store.workspaces[index] = store.workspaces[index].withIconEmoji(icon)
            }
        }
        func sessionIsCurrent() -> Bool {
            !isClosed && taskScope.isActive && client === apiClient
                && store.currentUser?.id == userID
        }
        func stillCurrent() -> Bool {
            sessionIsCurrent() && iconEdits[jid]?.revision == revision
        }
        defer {
            if stillCurrent() { iconEdits[jid]?.inFlight = false }
        }

        apply(normalized)
        workspaceSidebarPrefs.setCustomIcon(nil, for: jid)
        do {
            let persisted = try await client.updateWorkspaceIcon(jid: jid, iconEmoji: normalized)
            guard stillCurrent() else {
                // A confirmed earlier write changes the fallback without replacing the pending icon.
                if sessionIsCurrent(), iconEdits[jid]?.inFlight == true {
                    iconEdits[jid]?.rollbackServerIcon = persisted
                    iconEdits[jid]?.rollbackLegacyIcon = nil
                }
                return .failure(CancellationError())
            }
            apply(persisted)
            store.saveStateCacheIfChanged("workspaces", value: store.workspaces)
            return .success(persisted)
        } catch {
            guard stillCurrent() else { return .failure(error) }
            apply(iconEdits[jid]?.rollbackServerIcon)
            workspaceSidebarPrefs.setCustomIcon(iconEdits[jid]?.rollbackLegacyIcon, for: jid)
            if !Task.isCancelled && !(error is CancellationError) {
                store.showToast("工作区图标保存失败，已恢复原图标。请检查权限和服务器版本后重试")
            }
            return .failure(error)
        }
    }
}
