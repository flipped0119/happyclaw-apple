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
    private final class WeakPrefsBox {
        weak var value: WorkspaceSidebarPrefsStore?
        init(_ value: WorkspaceSidebarPrefsStore) { self.value = value }
    }

    private struct PrefsMutationTracker {
        let box: WeakPrefsBox
        var tokenBySessionKey: [String: UInt64] = [:]
        var activeOperationBySessionKey: [String: (id: UUID, task: Task<Bool, Never>)] = [:]
    }

    private static var mutationTrackers: [ObjectIdentifier: PrefsMutationTracker] = [:]
    private static var nextMutationToken: UInt64 = 0
    @TaskLocal private static var activeSerializedKey: String?

    static func isInsideSerializedSession(_ runtimeKey: String) -> Bool {
        activeSerializedKey == runtimeKey
    }

    /// Invalidates any in-flight or queued group/pin mutations for a removed session so delayed
    /// rollbacks cannot restore deleted group metadata onto a same-ID recreated session.
    static func invalidateSession(_ runtimeKey: String, in prefs: WorkspaceSidebarPrefsStore?) {
        guard let prefs else { return }
        _ = beginMutation(for: runtimeKey, in: prefs)
    }

    /// Serializes pin/group transitions per `(prefs, sessionKey)` across all entry points (sidebar
    /// coordinator, chat header, quick switcher, keyboard shortcuts, macOS list) so overlapping
    /// moves/unpins settle in order and never leave a restored pin masking a persisted custom group.
    private static func serialized(
        for runtimeKey: String,
        in prefs: WorkspaceSidebarPrefsStore?,
        operation: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        guard let prefs else {
            return await $activeSerializedKey.withValue(runtimeKey) {
                await operation()
            }
        }
        mutationTrackers = mutationTrackers.filter { $0.value.box.value != nil }
        let id = ObjectIdentifier(prefs)
        var tracker = mutationTrackers[id] ?? PrefsMutationTracker(box: WeakPrefsBox(prefs))
        let previous = tracker.activeOperationBySessionKey[runtimeKey]?.task
        let opID = UUID()
        let task = Task<Bool, Never> { @MainActor in
            _ = await previous?.value
            let outcome = await $activeSerializedKey.withValue(runtimeKey) {
                await operation()
            }
            if var current = mutationTrackers[id], current.activeOperationBySessionKey[runtimeKey]?.id == opID {
                current.activeOperationBySessionKey.removeValue(forKey: runtimeKey)
                mutationTrackers[id] = current
            }
            return outcome
        }
        tracker.activeOperationBySessionKey[runtimeKey] = (opID, task)
        mutationTrackers[id] = tracker
        return await task.value
    }

    private static func beginMutation(for runtimeKey: String, in prefs: WorkspaceSidebarPrefsStore) -> UInt64 {
        mutationTrackers = mutationTrackers.filter { $0.value.box.value != nil }
        let id = ObjectIdentifier(prefs)
        var tracker = mutationTrackers[id] ?? PrefsMutationTracker(box: WeakPrefsBox(prefs))
        nextMutationToken &+= 1
        let token = nextMutationToken
        tracker.tokenBySessionKey[runtimeKey] = token
        mutationTrackers[id] = tracker
        return token
    }

    private static func isCurrentMutation(
        _ token: UInt64,
        for runtimeKey: String,
        in prefs: WorkspaceSidebarPrefsStore
    ) -> Bool {
        mutationTrackers[ObjectIdentifier(prefs)]?.tokenBySessionKey[runtimeKey] == token
    }

    /// Used by `AppStore.togglePinSession` so every pin entry point (chat header, quick switcher,
    /// keyboard shortcuts, macOS list) obeys single-slot mutual exclusion with fenced rollback.
    static func beginDirectPinGroupClear(
        for runtimeKey: String,
        in prefs: WorkspaceSidebarPrefsStore?
    ) -> (token: UInt64, previousGroupId: String)? {
        guard let prefs, let previousGroupId = prefs.customGroupId(forSessionKey: runtimeKey) else {
            return nil
        }
        let token = beginMutation(for: runtimeKey, in: prefs)
        prefs.assignSession(runtimeKey, toGroup: nil)
        return (token, previousGroupId)
    }

    static func rollbackDirectPinGroupClear(
        token: UInt64,
        previousGroupId: String,
        for runtimeKey: String,
        in prefs: WorkspaceSidebarPrefsStore?
    ) {
        guard let prefs, isCurrentMutation(token, for: runtimeKey, in: prefs) else { return }
        prefs.assignSession(runtimeKey, toGroup: previousGroupId, clearsArchiveOnAssign: false)
    }

    static func rollbackDirectPinGroupClear(
        _ clear: (token: UInt64, previousGroupId: String)?,
        for runtimeKey: String,
        in prefs: WorkspaceSidebarPrefsStore?
    ) {
        guard let clear else { return }
        rollbackDirectPinGroupClear(token: clear.token, previousGroupId: clear.previousGroupId, for: runtimeKey, in: prefs)
    }

    /// Checks whether a session may be deleted directly or is protected because it is unarchived
    /// and currently resides in a custom sidebar group.
    public static func deleteEligibility(
        workspaceJid: String,
        session: SessionInfo,
        prefs: WorkspaceSidebarPrefsStore?
    ) -> HCSidebarDeleteEligibility {
        deleteEligibility(workspaceJid: workspaceJid, sessionId: session.id, prefs: prefs)
    }

    public static func deleteEligibility(
        workspaceJid: String,
        sessionId: String,
        prefs: WorkspaceSidebarPrefsStore?
    ) -> HCSidebarDeleteEligibility {
        guard let prefs else { return .allowed }
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        let isArchived = prefs.isSessionArchived(runtimeKey) || prefs.isArchived(workspaceJid)
        return HCSidebarSessionRemovalPolicy.eligibility(
            isArchived: isArchived,
            customGroupId: prefs.customGroupId(forSessionKey: runtimeKey),
            groups: prefs.customGroups
        )
    }

    private struct MutationIdentityFence {
        let identityNamespace: String
        let identityGeneration: UUID
        let prefsIdentityEpoch: UInt64
        let sessionIdentityEpoch: Int

        @MainActor
        init(runtimeKey: String, store: AppStore, prefs: WorkspaceSidebarPrefsStore?) {
            identityNamespace = store.identityNamespace
            identityGeneration = store.ownership.identityGeneration
            prefsIdentityEpoch = prefs?.accountIdentityEpoch ?? 0
            sessionIdentityEpoch = store.sessionPaging.sessionIdentityEpochByKey[runtimeKey] ?? 0
        }

        @MainActor
        func isValid(runtimeKey: String, store: AppStore, prefs: WorkspaceSidebarPrefsStore?) -> Bool {
            store.identityNamespace == identityNamespace
                && store.ownership.identityGeneration == identityGeneration
                && (prefs?.accountIdentityEpoch ?? 0) == prefsIdentityEpoch
                && (store.sessionPaging.sessionIdentityEpochByKey[runtimeKey] ?? 0) == sessionIdentityEpoch
        }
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
        let fence = MutationIdentityFence(runtimeKey: runtimeKey, store: store, prefs: prefs)
        return await serialized(for: runtimeKey, in: prefs) {
            await performMoveSessionToGroup(
                workspaceJid: workspaceJid,
                session: session,
                runtimeKey: runtimeKey,
                identityFence: fence,
                groupId: groupId,
                store: store,
                prefs: prefs,
                remoteSync: remoteSync
            )
        }
    }

    private static func performMoveSessionToGroup(
        workspaceJid: String,
        session: SessionInfo,
        runtimeKey: String,
        identityFence: MutationIdentityFence,
        groupId: String?,
        store: AppStore,
        prefs: WorkspaceSidebarPrefsStore,
        remoteSync: (any SidebarCustomGroupRemoteSyncing)?
    ) async -> Bool {
        let scope = store.taskScope
        guard scope.isActive,
              AppLockActionGate.allows(store),
              identityFence.isValid(runtimeKey: runtimeKey, store: store, prefs: prefs)
        else { return false }
        let previousGroupId = prefs.customGroupId(forSessionKey: runtimeKey)
        let wasArchived = prefs.isSessionArchived(runtimeKey)
        let archiveRevBefore = prefs.archiveRevision(for: runtimeKey)
        let targetGroup = groupId.flatMap { id in prefs.customGroups.first { $0.id == id } }
        let validatedTargetId = targetGroup?.id
        let latestSession = currentSession(workspaceJid: workspaceJid, sessionId: session.id, in: store) ?? session
        let wasPinned = latestSession.isPinned
        let mutationToken = beginMutation(for: runtimeKey, in: prefs)

        // Optimistically update local group assignment first so single-slot UI reflects immediately.
        prefs.assignSession(runtimeKey, toGroup: validatedTargetId)

        func restorePreviousGroupAndArchive() {
            prefs.assignSession(runtimeKey, toGroup: previousGroupId, clearsArchiveOnAssign: false)
            if wasArchived && prefs.archiveRevision(for: runtimeKey) == archiveRevBefore {
                prefs.setSessionArchived(true, for: runtimeKey)
            }
        }

        func isFenceIntact() -> Bool {
            scope.isActive
                && identityFence.isValid(runtimeKey: runtimeKey, store: store, prefs: prefs)
                && isCurrentMutation(mutationToken, for: runtimeKey, in: prefs)
        }

        var didUnpin = false
        if validatedTargetId != nil, wasPinned {
            await store.togglePinSession(workspaceJid: workspaceJid, session: latestSession)
            guard isFenceIntact() else { return false }
            let stillPinned = currentSession(workspaceJid: workspaceJid, sessionId: session.id, in: store)?.isPinned ?? true
            if stillPinned {
                // Server unpin failed and rolled back: restore prior local group/archive assignment too.
                restorePreviousGroupAndArchive()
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
                guard isFenceIntact() else { return false }
                restorePreviousGroupAndArchive()
                if didUnpin, let latest = currentSession(workspaceJid: workspaceJid, sessionId: session.id, in: store), !latest.isPinned {
                    await store.togglePinSession(workspaceJid: workspaceJid, session: latest)
                }
                guard isFenceIntact() else { return false }
                store.showToast("更新分组失败：\(error.localizedDescription)")
                return false
            }
            guard isFenceIntact() else { return false }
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
    /// restoring the custom group if pinning fails (fenced against newer operations, session removals,
    /// archive updates, and account identity switches).
    @discardableResult
    public static func togglePinSession(
        workspaceJid: String,
        session: SessionInfo,
        store: AppStore,
        prefs: WorkspaceSidebarPrefsStore?,
        remoteSync: (any SidebarCustomGroupRemoteSyncing)? = nil
    ) async -> Bool {
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: session.id)
        let fence = MutationIdentityFence(runtimeKey: runtimeKey, store: store, prefs: prefs)
        return await serialized(for: runtimeKey, in: prefs) {
            await performTogglePinSession(
                workspaceJid: workspaceJid,
                session: session,
                runtimeKey: runtimeKey,
                identityFence: fence,
                store: store,
                prefs: prefs,
                remoteSync: remoteSync
            )
        }
    }

    private static func performTogglePinSession(
        workspaceJid: String,
        session: SessionInfo,
        runtimeKey: String,
        identityFence: MutationIdentityFence,
        store: AppStore,
        prefs: WorkspaceSidebarPrefsStore?,
        remoteSync: (any SidebarCustomGroupRemoteSyncing)?
    ) async -> Bool {
        let scope = store.taskScope
        guard scope.isActive,
              AppLockActionGate.allows(store),
              identityFence.isValid(runtimeKey: runtimeKey, store: store, prefs: prefs)
        else { return false }
        let latestSession = currentSession(workspaceJid: workspaceJid, sessionId: session.id, in: store) ?? session
        let willPin = !latestSession.isPinned
        let previousGroupId = willPin ? prefs?.customGroupId(forSessionKey: runtimeKey) : nil
        let mutationToken = prefs.map { beginMutation(for: runtimeKey, in: $0) }

        func isFenceIntact() -> Bool {
            guard scope.isActive,
                  identityFence.isValid(runtimeKey: runtimeKey, store: store, prefs: prefs)
            else { return false }
            if let prefs, let mutationToken, !isCurrentMutation(mutationToken, for: runtimeKey, in: prefs) {
                return false
            }
            return true
        }

        if willPin, previousGroupId != nil {
            prefs?.assignSession(runtimeKey, toGroup: nil, clearsArchiveOnAssign: false)
        }

        await store.togglePinSession(workspaceJid: workspaceJid, session: latestSession)
        guard isFenceIntact() else { return false }
        let settledPinned = currentSession(workspaceJid: workspaceJid, sessionId: session.id, in: store)?.isPinned ?? latestSession.isPinned
        guard settledPinned == willPin else {
            if let previousGroupId {
                // Restore previous custom group without altering the session's archive state.
                prefs?.assignSession(runtimeKey, toGroup: previousGroupId, clearsArchiveOnAssign: false)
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
                guard isFenceIntact() else { return false }
                prefs?.assignSession(runtimeKey, toGroup: previousGroupId, clearsArchiveOnAssign: false)
                if let latest = currentSession(workspaceJid: workspaceJid, sessionId: session.id, in: store), latest.isPinned {
                    await store.togglePinSession(workspaceJid: workspaceJid, session: latest)
                }
                guard isFenceIntact() else { return false }
                store.showToast("置顶同步失败：\(error.localizedDescription)")
                return false
            }
            guard isFenceIntact() else { return false }
        }
        return true
    }

    private static func currentSession(workspaceJid: String, sessionId: String, in store: AppStore) -> SessionInfo? {
        store.sessionsByWorkspace[workspaceJid]?.first { $0.id == sessionId }
    }
}
