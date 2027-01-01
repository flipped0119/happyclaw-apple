import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension HCSessionSwitchHistoryStore {
    // MARK: - Persistent Local Human Interaction Timestamps (FLP-516)

    public static func customOrderAccountKey(for store: AppStore) -> String? {
        let namespace = store.identityNamespace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !namespace.isEmpty, namespace != "signed-out" else { return nil }
        let rawUserId = store.sharedData.cachedAccountUserId ?? store.currentUser?.id
        let trimmedUserId = rawUserId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let uid = trimmedUserId, !uid.isEmpty {
            return "\(namespace).uid.\(uid)"
        }
        return namespace
    }

    public static func persistentAccountKey(for store: AppStore, account: AccountSession? = nil) -> String? {
        let persists = account?.transports.persistsState ?? store.persistsSessionState
        if let base = customOrderAccountKey(for: store) {
            return persists ? base : "ephemeral:\(base)"
        }
        if let account, !account.isClosed {
            return "ephemeral:\(account.id.rawValue.uuidString)"
        }
        return "ephemeral:store:\(UInt(bitPattern: ObjectIdentifier(store)))"
    }

    public static func savedCustomWorkspaceOrder(for store: AppStore, account: AccountSession? = nil) -> [String] {
        HCWorkspaceCustomOrderStore(
            userDefaults: store.userDefaults,
            accountKey: customOrderAccountKey(for: store),
            isPersistent: account?.transports.persistsState ?? store.persistsSessionState
        ).loadOrder()
    }

    public static func humanInteractionStorageKey(for accountId: String) -> String {
        "\(humanInteractionDefaultsKeyPrefix).\(accountId)"
    }

    public func recordHumanInteraction(
        accountId: String,
        workspaceJid: String,
        sessionId: String?,
        at date: Date = Date(),
        userDefaults overrideDefaults: UserDefaults? = nil,
        isPersistent overridePersistent: Bool? = nil
    ) {
        let normalizedAccount = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedWs = workspaceJid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedAccount.isEmpty, !trimmedWs.isEmpty else { return }
        let timestampMs = Int64((date.timeIntervalSince1970 * 1_000).rounded())
        guard timestampMs > 0 else { return }

        let defaults = overrideDefaults ?? userDefaults
        let persists = (overridePersistent ?? isPersistent) && !normalizedAccount.hasPrefix("ephemeral:")
        let cacheKey = HumanInteractionCacheKey(defaultsID: ObjectIdentifier(defaults), accountId: normalizedAccount)
        var snapshot = resolvedHumanInteractions(
            for: cacheKey, defaults: defaults, persists: persists
        )
        let runtimeKey: String? = {
            guard let trimmedSid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmedSid.isEmpty else { return nil }
            return SessionAddress.runtimeJid(workspaceJid: trimmedWs, sessionId: trimmedSid)
        }()
        let changed = snapshot.record(
            workspaceJid: trimmedWs,
            sessionRuntimeKey: runtimeKey,
            timestampMs: timestampMs,
            maxEntries: maxHumanInteractionEntries
        )
        humanInteractionsByKey[cacheKey] = snapshot
        guard changed else { return }
        if persists, let data = snapshot.encoded() {
            defaults.set(data, forKey: Self.humanInteractionStorageKey(for: normalizedAccount))
        }
        humanInteractionRevision &+= 1
    }

    public func recordHumanInteraction(
        for store: AppStore,
        account: AccountSession? = nil,
        workspaceJid: String,
        sessionId: String?,
        at date: Date? = nil
    ) {
        ensureObserving(store.appEnvironment)
        guard let accountId = Self.persistentAccountKey(for: store, account: account) else { return }
        let persists = account?.transports.persistsState ?? store.persistsSessionState
        recordHumanInteraction(
            accountId: accountId,
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            at: date ?? store.now(),
            userDefaults: store.userDefaults,
            isPersistent: persists
        )
    }

    public func lastHumanInteractionMsByWorkspace(
        accountId: String,
        userDefaults overrideDefaults: UserDefaults? = nil,
        isPersistent overridePersistent: Bool? = nil
    ) -> [String: Int64] {
        _ = humanInteractionRevision
        return loadHumanInteractions(
            accountId: accountId, overrideDefaults: overrideDefaults, overridePersistent: overridePersistent
        ).workspaces
    }

    public func lastHumanInteractionMsBySession(
        accountId: String,
        userDefaults overrideDefaults: UserDefaults? = nil,
        isPersistent overridePersistent: Bool? = nil
    ) -> [String: Int64] {
        _ = humanInteractionRevision
        return loadHumanInteractions(
            accountId: accountId, overrideDefaults: overrideDefaults, overridePersistent: overridePersistent
        ).sessions
    }

    public func humanInteractionMaps(
        for store: AppStore,
        account: AccountSession? = nil
    ) -> (workspaces: [String: Int64], sessions: [String: Int64]) {
        _ = humanInteractionRevision
        guard let accountId = Self.persistentAccountKey(for: store, account: account) else {
            return ([:], [:])
        }
        let persists = account?.transports.persistsState ?? store.persistsSessionState
        let snapshot = loadHumanInteractions(
            accountId: accountId,
            overrideDefaults: store.userDefaults,
            overridePersistent: persists
        )
        return (snapshot.workspaces, snapshot.sessions)
    }

    public func clearHumanInteractions(
        forAccount accountId: String,
        removePersisted: Bool = true,
        userDefaults overrideDefaults: UserDefaults? = nil
    ) {
        let normalizedAccount = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedAccount.isEmpty else { return }
        let defaults = overrideDefaults ?? userDefaults
        let cacheKey = HumanInteractionCacheKey(defaultsID: ObjectIdentifier(defaults), accountId: normalizedAccount)
        let hadInMemory = humanInteractionsByKey.removeValue(forKey: cacheKey) != nil
        var hadPersisted = false
        if removePersisted, !normalizedAccount.hasPrefix("ephemeral:") {
            let storageKey = Self.humanInteractionStorageKey(for: normalizedAccount)
            hadPersisted = defaults.object(forKey: storageKey) != nil
            defaults.removeObject(forKey: storageKey)
        }
        if hadInMemory || hadPersisted {
            humanInteractionRevision &+= 1
        }
    }

    private func loadHumanInteractions(
        accountId: String,
        overrideDefaults: UserDefaults?,
        overridePersistent: Bool?
    ) -> HCHumanInteractionTimestamps {
        let normalizedAccount = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedAccount.isEmpty else { return HCHumanInteractionTimestamps() }
        let defaults = overrideDefaults ?? userDefaults
        let persists = (overridePersistent ?? isPersistent) && !normalizedAccount.hasPrefix("ephemeral:")
        let cacheKey = HumanInteractionCacheKey(defaultsID: ObjectIdentifier(defaults), accountId: normalizedAccount)
        let snapshot = resolvedHumanInteractions(for: cacheKey, defaults: defaults, persists: persists)
        if !snapshot.isEmpty {
            humanInteractionsByKey[cacheKey] = snapshot
        }
        return snapshot
    }

    private func resolvedHumanInteractions(
        for cacheKey: HumanInteractionCacheKey,
        defaults: UserDefaults,
        persists: Bool
    ) -> HCHumanInteractionTimestamps {
        if let cached = humanInteractionsByKey[cacheKey] {
            return cached
        }
        guard persists,
              let data = defaults.data(forKey: Self.humanInteractionStorageKey(for: cacheKey.accountId)),
              let decoded = HCHumanInteractionTimestamps.decode(from: data, maxEntries: maxHumanInteractionEntries) else {
            return HCHumanInteractionTimestamps()
        }
        return decoded
    }
}
