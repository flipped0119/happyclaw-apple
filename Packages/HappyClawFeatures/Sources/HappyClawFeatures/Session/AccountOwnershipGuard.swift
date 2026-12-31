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

    static let unattributedDraftOwner = "__happyclaw_unattributed__"
    static let pendingLocalStoreQuarantineDefaultsKey = "happyclaw.ios.pending_local_store_quarantine.v1"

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
        do {
            _ = try FileManager.default.attributesOfItem(atPath: manager.accountDirectoryURL(for: account).path)
            return false
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return true
        } catch {
            return false
        }
    }
}

extension AccountSession {
    public var identityGeneration: UUID { store.ownership.identityGeneration }
    public var ownershipState: AccountOwnershipState { store.ownership.state }
    /// True for ephemeral/demo sessions or persistent sessions whose live server ownership has been verified.
    public var hasVerifiedOwnership: Bool {
        if isEphemeral { return true }
        if case .verified = ownershipState { return true }
        return false
    }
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
        if persistsSessionState, !user.id.isEmpty { removeForeignLocalDrafts(for: user.id) }
        sharedData.currentUser = user
        guard !user.id.isEmpty, persistsSessionState, identityNamespace != "signed-out",
              taskScope.isActive else { return }
        ownership.authenticatingUserId = user.id
        let token = ownership.identityGeneration

        // Fence the router synchronously, even if the original disk open is suspended.
        let reader = accountSession?.localStoreReader
        if let session = accountSession, reader == nil, !session.isMountingLocalStore {
            let resolvedServer = session.serverURL.isEmpty ? serverURLString : session.serverURL
            let diskUnavailable = session.localStoreMountFailed || (
                !resolvedServer.isEmpty && !AccountOwnershipGuard.isDiskLocalStoreAbsent(
                    allowsDiskLocalStore: appEnvironment?.allowsDiskLocalStore ?? true,
                    serverURL: resolvedServer,
                    username: session.username ?? user.username,
                    rootDirectory: appEnvironment?.localStoreRootDirectory
                )
            )
            if diskUnavailable {
                if let previous {
                    clearIdentityDrafts()
                    resetAccountCachesAndLocalStoreForUserIdChange(
                        previousUserId: previous, newUserId: user.id, priorCheck: nil
                    )
                }
                pendingOutgoing.removeAll()
                ownership.transition(to: .mismatchQuarantined)
                chatError = "无法核验磁盘上的账号数据，已暂停发送。请重新登录。"
                return
            }
        }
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
            guard isolatePreviousIdentity(
                previous, replacingWith: user.id, priorCheck: priorCheck, quarantineSQLiteOutbox: conflict
            ) else { return }
        }
        guard reader != nil || accountSession?.isMountingLocalStore == true else {
            let outcome = conflict
                ? ReconcileOutcome(decision: .quarantine, hasPositiveEvidence: false)
                : reconcileSources(user.id, sqliteOwner: nil)
            finishVerification(
                user.id,
                decision: outcome.decision,
                entries: [],
                claimUnownedLocalDrafts: previous == nil && outcome.decision == .accept && outcome.hasPositiveEvidence
            )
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

    private struct ReconcileOutcome {
        let decision: Decision
        let hasPositiveEvidence: Bool
    }

    private func reconcileSources(_ id: String, sqliteOwner: String?, unownedPendingOutbox: Bool = false) -> ReconcileOutcome {
        let defaultsOwner = userDefaults.string(forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
        // Read errors are retried by loadPersistedOutbox with sending suspended
        // until recovery. Never treat an unreadable file as an ownerless one.
        let manifest = try? OwnedOutbox.header(in: outboxDirectory)
        let owners = Set([sqliteOwner, defaultsOwner, manifest?.ownerUserId].compactMap { $0 }.filter { !$0.isEmpty })
        let conflict = owners.first { $0 != id }
        let unknown = manifest != nil && (manifest?.ownerUserId?.isEmpty ?? true)
        guard unknown || conflict != nil || unownedPendingOutbox else {
            return ReconcileOutcome(decision: .accept, hasPositiveEvidence: owners.contains(id))
        }
        let shouldQuarantine = unknown || unownedPendingOutbox || owners.count > 1
        guard isolatePreviousIdentity(
            conflict ?? "", replacingWith: id, quarantineSQLiteOutbox: shouldQuarantine
        ) else { return ReconcileOutcome(decision: .failed, hasPositiveEvidence: false) }
        return ReconcileOutcome(decision: shouldQuarantine ? .quarantine : .replaced, hasPositiveEvidence: false)
    }

    private func verifyOwnership(_ id: String, token: UUID, isolated: Bool, quarantine: Bool) async {
        do {
            // A synchronous identity fence may already have detached the old pool.
            // Read only after its replacement is stable, including on repeated auth.
            await accountSession?.userChangeLocalStoreResetTask?.value
            guard admitsIdentity(token) else { return }
            guard let session = accountSession, let reader = session.localStoreReader else {
                throw CocoaError(.fileReadUnknown)
            }
            let sqliteOwner = try await reader.fetchAccountUserId()
            var pendingOutboxCount = 0
            var hasContents = false
            if sqliteOwner == nil, !isolated {
                pendingOutboxCount = try await reader.pendingOutboxCount()
                hasContents = try await reader.hasAccountContents()
            }
            guard admitsIdentity(token) else { return }
            let outcome = reconcileSources(id, sqliteOwner: sqliteOwner, unownedPendingOutbox: pendingOutboxCount > 0)
            let decision = outcome.decision
            let claimUnownedLocalDrafts = !isolated && decision == .accept && outcome.hasPositiveEvidence
            guard decision != .failed else { return }
            let cacheOnly = hasContents && pendingOutboxCount == 0 && decision == .accept
            if cacheOnly {
                resetAccountCachesAndLocalStoreForUserIdChange(
                    previousUserId: "", newUserId: id, priorCheck: nil, cacheOnly: true
                )
            }
            if cacheOnly || decision != .accept {
                await session.userChangeLocalStoreResetTask?.value
                guard admitsIdentity(token) else { return }
            }
            guard !session.localStoreMountFailed, !session.quarantinedLegacyOutbox,
                  decision != .quarantine, !quarantine else {
                finishVerification(id, decision: .quarantine, entries: [], claimUnownedLocalDrafts: false)
                return
            }
            if cacheOnly && session.pendingDiskResetTarget != nil { throw CocoaError(.fileWriteUnknown) }
            if sqliteOwner == nil || decision != .accept {
                try await session.activeEventRouter.commitAccountUserId(id)
            }
            guard admitsIdentity(token) else { return }
            let confirmed = try await session.localStoreReader?.fetchAccountUserId()
            guard admitsIdentity(token) else { return }
            guard confirmed == id else { throw CocoaError(.fileWriteUnknown) }
            let entries = try await session.localStoreReader?.fetchOutbox() ?? []
            guard admitsIdentity(token) else { return }
            let finalOutcome = reconcileSources(id, sqliteOwner: id)
            finishVerification(
                id,
                decision: finalOutcome.decision,
                entries: entries,
                claimUnownedLocalDrafts: finalOutcome.decision == .accept && claimUnownedLocalDrafts
            )
        } catch {
            guard admitsIdentity(token) else { return }
            ownership.transition(to: .mismatchQuarantined)
            pendingOutgoing.removeAll()
            chatError = "无法确认本地数据归属，已暂停发送。"
        }
    }

    private func finishVerification(
        _ id: String,
        decision: Decision,
        entries: [LocalOutboxEntry],
        claimUnownedLocalDrafts: Bool = false
    ) {
        guard decision != .failed else { return }
        if decision == .quarantine {
            pendingOutgoing.removeAll()
            ownership.transition(to: .mismatchQuarantined)
            chatError = "旧账号数据归属不一致，待发消息已隔离。请重新登录后发送。"
            return
        }
        isolateUnverifiedLocalDrafts(for: id, allowClaimingUnowned: claimUnownedLocalDrafts)
        sharedData.cachedAccountUserId = id
        userDefaults.set(id, forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
        accountSession?.rebindWorkspacePreferences(userId: id)
        sharedData.outboxReadFailed = false
        ownership.transition(to: .verified(userId: id))
        persistLocalDraftOwners()
        restoreOwnedOutbox(entries)
        loadPersistedOutbox(mergeIntoExisting: true)
        pushCloudSnapshotIfEnabled()
    }

    private var localDraftOwners: [String: String] {
        get { userDefaults.dictionary(forKey: "happyclaw.draft_owners.v1") as? [String: String] ?? [:] }
        set { userDefaults.set(newValue, forKey: "happyclaw.draft_owners.v1") }
    }

    func persistLocalDraftOwners() {
        let keys = Set(draftsBySessionKey.keys).union(draftDeletions.keys)
        var owners = localDraftOwners.filter { keys.contains($0.key) }
        if let id = ownership.verifiedUserId {
            let prefix = identityNamespace + "::"
            for key in keys where key.hasPrefix(prefix) && (owners[key]?.isEmpty ?? true) {
                owners[key] = id
            }
        }
        localDraftOwners = owners
    }

    private func removeForeignLocalDrafts(for id: String) {
        let prefix = identityNamespace + "::"
        let foreign = Set(localDraftOwners.filter { $0.key.hasPrefix(prefix) && !$0.value.isEmpty && $0.value != id }.keys)
        clearRemovedLocalDrafts(foreign)
    }

    private func isolateUnverifiedLocalDrafts(for id: String, allowClaimingUnowned: Bool) {
        let prefix = identityNamespace + "::"
        let owners = localDraftOwners
        let keys = Set(draftsBySessionKey.keys).union(draftDeletions.keys)
        var removedKeys: Set<String> = []
        for key in keys where key.hasPrefix(prefix) {
            let owner = owners[key]
            if owner == id { continue }
            if (owner?.isEmpty ?? true) && allowClaimingUnowned { continue }
            removedKeys.insert(key)
        }
        clearRemovedLocalDrafts(removedKeys)
    }

    private func clearRemovedLocalDrafts(_ removedKeys: Set<String>) {
        guard !removedKeys.isEmpty else { return }
        for key in removedKeys {
            draftsBySessionKey[key] = nil
            draftDeletions[key] = nil
        }
        if let activeKey = activeSessionKey, removedKeys.contains(draftKey(activeKey)) {
            isSwitchingSessionDraft = true
            composerText = ""
            isSwitchingSessionDraft = false
        }
        appEnvironment?.syncComposerDraftsFromStore(self, onlyScopedKeys: removedKeys)
        saveLocalDrafts()
    }

    func hasPersistedPendingLocalStoreDiskWipe() -> Bool {
        guard persistsSessionState, identityNamespace != "signed-out" else { return false }
        return userDefaults.bool(forKey: scopedDefaultsKey(Self.pendingLocalStoreDiskWipeDefaultsKey))
    }

    func hasPersistedPendingLocalStoreQuarantine() -> Bool {
        guard persistsSessionState, identityNamespace != "signed-out" else { return false }
        return userDefaults.bool(forKey: scopedDefaultsKey(AccountOwnershipGuard.pendingLocalStoreQuarantineDefaultsKey))
    }

    func markPendingLocalStoreDiskWipe(_ pending: Bool, quarantineOutbox: Bool = false) {
        accountSession?.pendingPreMountDiskWipe = pending
        if pending {
            if quarantineOutbox { accountSession?.pendingPreMountQuarantineOutbox = true }
        } else {
            accountSession?.pendingPreMountQuarantineOutbox = false
        }
        guard persistsSessionState, identityNamespace != "signed-out" else { return }
        let wipeKey = scopedDefaultsKey(Self.pendingLocalStoreDiskWipeDefaultsKey)
        let quarantineKey = scopedDefaultsKey(AccountOwnershipGuard.pendingLocalStoreQuarantineDefaultsKey)
        if pending {
            userDefaults.set(true, forKey: wipeKey)
            if quarantineOutbox { userDefaults.set(true, forKey: quarantineKey) }
        } else {
            userDefaults.removeObject(forKey: wipeKey)
            userDefaults.removeObject(forKey: quarantineKey)
        }
    }

    func preserveLocalDraftOwnershipOnClose(verifiedOwner: String?, markUnattributed: Bool) {
        let keys = Set(draftsBySessionKey.keys).union(draftDeletions.keys)
        let prefix = identityNamespace + "::"
        let persistedOwner = userDefaults.string(forKey: scopedDefaultsKey(Self.lastUserIdDefaultsKey))
        let resolvedOwner = [verifiedOwner, persistedOwner].compactMap { $0 }.first { !$0.isEmpty }
        guard let fallback = resolvedOwner ?? (markUnattributed ? AccountOwnershipGuard.unattributedDraftOwner : nil) else {
            return
        }
        var owners = localDraftOwners.filter { keys.contains($0.key) }
        var changed = false
        for key in keys where key.hasPrefix(prefix) && (owners[key]?.isEmpty ?? true) {
            owners[key] = fallback
            changed = true
        }
        if changed {
            localDraftOwners = owners
        }
    }

    private func isolatePreviousIdentity(
        _ previous: String,
        replacingWith id: String,
        priorCheck: Task<Bool, Never>? = nil,
        quarantineSQLiteOutbox: Bool = false
    ) -> Bool {
        cancelAllOutboxTasks()
        pendingOutgoing.removeAll()
        clearIdentityDrafts()
        resetAccountCachesAndLocalStoreForUserIdChange(
            previousUserId: previous,
            newUserId: id,
            priorCheck: priorCheck,
            quarantineSQLiteOutbox: quarantineSQLiteOutbox
        )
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
        guard isolatePreviousIdentity("", replacingWith: owner, quarantineSQLiteOutbox: true) else { return }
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
