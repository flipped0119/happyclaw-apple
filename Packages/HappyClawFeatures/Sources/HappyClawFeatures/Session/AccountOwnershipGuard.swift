import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

public enum AccountOwnershipState: Equatable, Sendable {
    case unverifiedRestoring
    case verified(userId: String)
    case mismatchQuarantined
}

@MainActor
final class AccountOwnershipGuard {
    private(set) var state: AccountOwnershipState = .unverifiedRestoring
    private(set) var identityGeneration = UUID()
    var verification: Task<Void, Never>?
    var authenticatingUserId: String?

    private var mountWaiter: CheckedContinuation<Void, Never>?

    func waitForMount() async {
        await withCheckedContinuation { mountWaiter = $0 }
    }

    func mountFinished() {
        mountWaiter?.resume()
        mountWaiter = nil
    }

    var verifiedUserId: String? {
        if case let .verified(id) = state { return id }
        return nil
    }

    func transition(to next: AccountOwnershipState) {
        identityGeneration = UUID()
        state = next
    }

    func invalidate() {
        verification?.cancel()
        mountFinished()
        verification = nil
        authenticatingUserId = nil
        transition(to: .unverifiedRestoring)
    }

    static func isDiskLocalStoreAbsent(
        allowsDiskLocalStore: Bool,
        serverURL: String,
        username: String?,
        rootDirectory: URL?
    ) -> Bool {
        guard allowsDiskLocalStore else { return true }
        guard let username, !username.isEmpty, !serverURL.isEmpty,
              let account = try? AccountIdentityKey(serverURL: serverURL, userId: username),
              let manager = try? AccountDirectoryManager(rootDirectory: rootDirectory) else {
            return false
        }
        return !FileManager.default.fileExists(atPath: manager.accountDirectoryURL(for: account).path)
    }
}

extension AccountSession {
    public var identityGeneration: UUID { store.ownership.identityGeneration }
    public var ownershipState: AccountOwnershipState { store.ownership.state }
}

extension AppStore {
    var maySubmitOutbox: Bool {
        guard taskScope.isActive else { return false }
        guard persistsSessionState else { return true }
        guard let id = ownership.verifiedUserId else { return false }
        return id == currentUser?.id && identityNamespace != "signed-out"
    }

    func activateOwnershipNamespace(_ namespace: String) {
        guard namespace != identityNamespace else { return }
        if identityNamespace != "signed-out" {
            cancelAllOutboxTasks()
            resetIdentityComposer()
        }
        ownership.invalidate()
        pendingOutgoing.removeAll()
        identityNamespace = namespace
    }

    /// Called only for a server response. A cached profile cannot authorize delivery.
    public func reconcileAuthenticatedAccountUser(_ user: UserPublic) {
        let previous = [ownership.authenticatingUserId, sharedData.cachedAccountUserId]
            .compactMap { $0 }.first { !$0.isEmpty && $0 != user.id }
        if ownership.authenticatingUserId == nil { pendingOutgoing.removeAll() }
        cancelAllOutboxTasks()
        ownership.invalidate()
        sharedData.currentUser = user
        guard !user.id.isEmpty, persistsSessionState, identityNamespace != "signed-out",
              taskScope.isActive else { return }
        ownership.authenticatingUserId = user.id
        let token = ownership.identityGeneration

        // Fence the router synchronously, even if the original disk open is suspended.
        let reader = accountSession?.localStoreReader
        var conflict = false
        var priorCheck: Task<Bool, Never>?
        if let previous {
            let defaults = userDefaults.string(forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
            conflict = defaults.map { !$0.isEmpty && $0 != previous } ?? false
            if let header = try? OwnedOutbox.header(in: outboxDirectory) {
                conflict = conflict || header.ownerUserId != previous
            }
            // The old pool must remain readable until this check completes.
            // Detach it immediately and let teardown await only this read.
            if let reader {
                priorCheck = Task {
                    do {
                        guard let owner = try await reader.fetchAccountUserId() else {
                            return try await reader.hasAccountContents()
                        }
                        return owner != previous
                    } catch {
                        return true
                    }
                }
            }
            guard isolatePreviousIdentity(previous, replacingWith: user.id, priorCheck: priorCheck) else { return }
        }
        guard reader != nil || accountSession?.isMountingLocalStore == true else {
            let decision = conflict ? Decision.quarantine : reconcileSources(user.id, sqliteOwner: nil)
            finishVerification(user.id, decision: decision, entries: [])
            return
        }
        ownership.verification = taskScope.spawn { [weak self, conflict, priorCheck] in
            guard let self, self.admitsIdentity(token) else { return }
            if self.accountSession?.isMountingLocalStore == true {
                await self.ownership.waitForMount()
            }
            let sqliteConflict = await priorCheck?.value ?? false
            guard self.admitsIdentity(token) else { return }
            await self.verifyOwnership(user.id, token: token, isolated: previous != nil, quarantine: conflict || sqliteConflict)
        }
    }

    func admitsIdentity(_ token: UUID) -> Bool {
        taskScope.isActive && ownership.identityGeneration == token && !Task.isCancelled
    }

    private enum Decision { case accept, replaced, quarantine, failed }

    private func reconcileSources(_ id: String, sqliteOwner: String?, unknownRows: Bool = false) -> Decision {
        let defaultsOwner = userDefaults.string(forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
        // Read errors are retried by loadPersistedOutbox with sending suspended
        // until recovery. Never treat an unreadable file as an ownerless one.
        let manifest = try? OwnedOutbox.header(in: outboxDirectory)
        let owners = Set([sqliteOwner, defaultsOwner, manifest?.ownerUserId].compactMap { $0 })
        let conflict = owners.first { $0 != id }
        let unknown = manifest != nil && manifest?.ownerUserId == nil
        guard unknown || conflict != nil || unknownRows else { return .accept }
        guard isolatePreviousIdentity(conflict ?? "", replacingWith: id) else { return .failed }
        return unknown || unknownRows || owners.count > 1 ? .quarantine : .replaced
    }

    private func verifyOwnership(_ id: String, token: UUID, isolated: Bool, quarantine: Bool) async {
        do {
            guard let session = accountSession, let reader = session.localStoreReader else {
                throw CocoaError(.fileReadUnknown)
            }
            let sqliteOwner = try await reader.fetchAccountUserId()
            var unknownRows = false
            if sqliteOwner == nil, !isolated { unknownRows = try await reader.hasAccountContents() }
            guard admitsIdentity(token) else { return }
            let decision = reconcileSources(id, sqliteOwner: sqliteOwner, unknownRows: unknownRows)
            guard decision != .failed else { return }
            if sqliteOwner == nil || decision != .accept {
                try await session.activeEventRouter.commitAccountUserId(id)
            }
            guard admitsIdentity(token) else { return }
            let confirmed = try await session.localStoreReader?.fetchAccountUserId()
            guard admitsIdentity(token) else { return }
            guard confirmed == id else { throw CocoaError(.fileWriteUnknown) }
            let entries = try await session.localStoreReader?.fetchOutbox() ?? []
            guard admitsIdentity(token) else { return }
            let finalDecision = quarantine || decision == .quarantine ? Decision.quarantine : reconcileSources(id, sqliteOwner: id)
            finishVerification(id, decision: finalDecision, entries: entries)
        } catch {
            guard admitsIdentity(token) else { return }
            ownership.transition(to: .mismatchQuarantined)
            pendingOutgoing.removeAll()
            chatError = "无法确认本地数据归属，已暂停发送。"
        }
    }

    private func finishVerification(_ id: String, decision: Decision, entries: [LocalOutboxEntry]) {
        guard decision != .failed else { return }
        if decision == .quarantine {
            ownership.transition(to: .mismatchQuarantined)
            chatError = "旧账号数据归属不一致，待发消息已隔离。请重新登录后发送。"
            return
        }
        sharedData.cachedAccountUserId = id
        userDefaults.set(id, forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
        accountSession?.rebindWorkspacePreferences(userId: id)
        sharedData.outboxReadFailed = false
        ownership.transition(to: .verified(userId: id))
        restoreOwnedOutbox(entries)
        loadPersistedOutbox(mergeIntoExisting: true)
        pushCloudSnapshotIfEnabled()
    }

    var rejectsOwnerlessCloudDrafts: Bool {
        userDefaults.bool(forKey: scopedDefaultsKey("happyclaw.drafts.require_owner.v1"))
    }

    private func isolatePreviousIdentity(
        _ previous: String, replacingWith id: String, priorCheck: Task<Bool, Never>? = nil
    ) -> Bool {
        cancelAllOutboxTasks()
        pendingOutgoing.removeAll()
        userDefaults.set(true, forKey: scopedDefaultsKey("happyclaw.drafts.require_owner.v1"))
        clearIdentityDrafts()
        resetAccountCachesAndLocalStoreForUserIdChange(previousUserId: previous, newUserId: id, priorCheck: priorCheck)
        do {
            try OwnedOutbox.quarantine(in: outboxDirectory)
        } catch {
            ownership.transition(to: .mismatchQuarantined)
            chatError = "无法隔离旧账号的待发消息，已暂停发送。"
            return false
        }
        sharedData.cachedAccountUserId = id
        userDefaults.set(id, forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
        return true
    }

    func quarantineUnexpectedOutbox(owner: String) {
        guard isolatePreviousIdentity("", replacingWith: owner) else { return }
        finishVerification(owner, decision: .quarantine, entries: [])
    }

    private func clearIdentityDrafts() {
        let prefix = identityNamespace + "::"
        draftsBySessionKey = draftsBySessionKey.filter { !$0.key.hasPrefix(prefix) }
        draftDeletions = draftDeletions.filter { !$0.key.hasPrefix(prefix) }
        resetIdentityComposer()
        saveLocalDrafts()
    }

    private func resetIdentityComposer() {
        isSwitchingSessionDraft = true
        composerText = ""
        composerAttachments = []
        attachmentsBySessionKey = [:]
        replyingToMessageBySessionKey = [:]
        isSwitchingSessionDraft = false
        for scene in appEnvironment?.liveSceneSessions ?? [] where scene.accountSession?.store === self {
            scene.rebind(to: accountSession)
        }
    }
}

extension AppStore {
    func restoreOwnedOutbox(_ storedOutbox: [LocalOutboxEntry]) {
        let currentNow = now()
        for entry in storedOutbox {
            if currentNow.timeIntervalSince(entry.createdAt) >= HCMessageOutboxStore.retentionTTL {
                activeEventRouter.enqueueOutboxRemoval(clientMessageId: entry.clientMessageId)
                continue
            }
            if var existing = pendingOutgoing[entry.clientMessageId] {
                if existing.promotePersistedFlags(
                    draftCleared: entry.draftClearedOnPersist ?? false,
                    dispatched: entry.hasDispatched ?? false
                ) {
                    pendingOutgoing[entry.clientMessageId] = existing
                }
            } else {
                pendingOutgoing[entry.clientMessageId] = entry.asPendingOutgoingMessage(now: currentNow)
            }
        }
    }
}
