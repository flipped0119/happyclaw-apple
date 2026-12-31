import Foundation
import HappyClawCore
import HappyClawKit

/// Optional remote synchronization extension point for custom sidebar groups.
/// HappyClaw's current server protocol does not expose custom session group endpoints yet;
/// when omitted, transitions persist cleanly in local account-scoped `WorkspaceSidebarPrefsStore`.
public protocol SidebarCustomGroupRemoteSyncing: Sendable {
    func setSessionGroup(workspaceJid: String, sessionId: String, groupId: String?) async throws
}

/// Coordinates single-slot optimistic transitions between Pinned, Custom Sidebar Groups, and Recent,
/// with automatic rollback on remote pin/group failures and delete protection for unarchived grouped sessions.
@MainActor
public enum SidebarCustomGroupCoordinator {
    /// Checks whether a session may be deleted directly or is protected because it is unarchived
    /// and currently resides in a custom sidebar group.
    public static func deleteEligibility(
        workspaceJid: String,
        session: SessionInfo,
        prefs: WorkspaceSidebarPrefsStore?
    ) -> HCSidebarDeleteEligibility {
        guard let prefs else { return .allowed }
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
        let isArchived = prefs.isSessionArchived(runtimeKey) || prefs.isArchived(workspaceJid)
        return HCSidebarSessionRemovalPolicy.eligibility(
            isArchived: isArchived,
            customGroupId: prefs.customGroupId(forSessionKey: runtimeKey),
            groups: prefs.customGroups
        )
    }

    /// Moves a session into `groupId` (or removes it from its custom group when `groupId == nil`).
    /// Pinned sessions transition in one step: optimistically assigned to the group and unpinned,
    /// rolling back both group assignment and pin state if unpinning or optional remote sync fails.
    @discardableResult
    public static func moveSessionToGroup(
        workspaceJid: String,
        session: SessionInfo,
        groupId: String?,
        store: AppStore,
        prefs: WorkspaceSidebarPrefsStore,
        remoteSync: (any SidebarCustomGroupRemoteSyncing)? = nil
    ) async -> Bool {
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
        let previousGroupId = prefs.customGroupId(forSessionKey: runtimeKey)
        let targetGroup = groupId.flatMap { id in prefs.customGroups.first { $0.id == id } }
        let validatedTargetId = targetGroup?.id
        let wasPinned = session.isPinned

        // Optimistically update local group assignment first so single-slot UI reflects immediately.
        prefs.assignSession(runtimeKey, toGroup: validatedTargetId)

        var didUnpin = false
        if validatedTargetId != nil, wasPinned {
            await store.togglePinSession(workspaceJid: workspaceJid, session: session)
            let stillPinned = currentSession(workspaceJid: workspaceJid, sessionId: session.id, in: store)?.isPinned ?? true
            if stillPinned {
                // Server unpin failed and rolled back: restore prior local group assignment too.
                prefs.assignSession(runtimeKey, toGroup: previousGroupId)
                return false
            }
            didUnpin = true
        }

        if let remoteSync {
            do {
                try await remoteSync.setSessionGroup(
                    workspaceJid: workspaceJid,
                    sessionId: session.id,
                    groupId: validatedTargetId
                )
            } catch {
                prefs.assignSession(runtimeKey, toGroup: previousGroupId)
                if didUnpin, let latest = currentSession(workspaceJid: workspaceJid, sessionId: session.id, in: store), !latest.isPinned {
                    await store.togglePinSession(workspaceJid: workspaceJid, session: latest)
                }
                store.showToast("更新分组失败：\(error.localizedDescription)")
                return false
            }
        }

        if let targetGroup {
            store.showToast("已移入分组「\(targetGroup.name)」")
        } else if previousGroupId != nil {
            store.showToast("已移出分组")
        }
        return true
    }

    /// Toggles pin state for a session. When pinning a session that currently resides in a custom group,
    /// optimistically clears its custom group in the same step so it occupies only the Pinned slot,
    /// restoring the custom group if pinning fails.
    @discardableResult
    public static func togglePinSession(
        workspaceJid: String,
        session: SessionInfo,
        store: AppStore,
        prefs: WorkspaceSidebarPrefsStore?,
        remoteSync: (any SidebarCustomGroupRemoteSyncing)? = nil
    ) async -> Bool {
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
        let willPin = !session.isPinned
        let previousGroupId = willPin ? prefs?.customGroupId(forSessionKey: runtimeKey) : nil

        if willPin, previousGroupId != nil {
            prefs?.assignSession(runtimeKey, toGroup: nil)
        }

        await store.togglePinSession(workspaceJid: workspaceJid, session: session)
        let settledPinned = currentSession(workspaceJid: workspaceJid, sessionId: session.id, in: store)?.isPinned ?? session.isPinned
        guard settledPinned == willPin else {
            if let previousGroupId {
                prefs?.assignSession(runtimeKey, toGroup: previousGroupId)
            }
            return false
        }

        if willPin, previousGroupId != nil, let remoteSync {
            do {
                try await remoteSync.setSessionGroup(
                    workspaceJid: workspaceJid,
                    sessionId: session.id,
                    groupId: nil
                )
            } catch {
                prefs?.assignSession(runtimeKey, toGroup: previousGroupId)
                if let latest = currentSession(workspaceJid: workspaceJid, sessionId: session.id, in: store), latest.isPinned {
                    await store.togglePinSession(workspaceJid: workspaceJid, session: latest)
                }
                store.showToast("置顶同步失败：\(error.localizedDescription)")
                return false
            }
        }
        return true
    }

    private static func currentSession(workspaceJid: String, sessionId: String, in store: AppStore) -> SessionInfo? {
        store.sessionsByWorkspace[workspaceJid]?.first { $0.id == sessionId }
    }
}
