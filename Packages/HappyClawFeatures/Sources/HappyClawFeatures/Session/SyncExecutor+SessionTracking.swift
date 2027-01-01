import Foundation
import HappyClawCore
import HappyClawKit

@MainActor
extension AppStoreSyncExecutor {
    func beginMessageResyncTracking(domains: Set<HCSyncDomain>, keys: Set<String>) -> UUID? {
        guard domains.contains(.messages), !keys.isEmpty else { return nil }
        let token = UUID()
        for key in keys {
            activeMessageResyncTokensByKey[key, default: []].insert(token)
        }
        return token
    }

    func endMessageResyncTracking(token: UUID?, keys: Set<String>, store: AppStore) {
        guard let token else { return }
        for key in keys {
            activeMessageResyncTokensByKey[key]?.remove(token)
            if activeMessageResyncTokensByKey[key]?.isEmpty == true {
                activeMessageResyncTokensByKey.removeValue(forKey: key)
            }
            if !store.sessionContentLoadsInFlight.contains(key), !isMessageResyncInFlight(for: key) {
                store.loadingMessageKeys.remove(key)
            }
        }
    }

    static func resyncVisibleWorkspaceWorkItems(
        keys: Set<String>,
        store: AppStore,
        client: HappyClawAPIClient
    ) async -> HCRefreshOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard store.apiClient === client,
              store.currentUser?.role != "guest" else { return .reusedCache }
        let visibleMultiWorkspaces = Set(keys.map { SessionAddress.split($0).workspaceJid })
            .filter { jid in
                !jid.isEmpty && store.workspaces.first(where: { $0.jid == jid })?.workMode == "multi"
            }
            .sorted()
        guard !visibleMultiWorkspaces.isEmpty else { return .reusedCache }
        var hadFailure = false
        var hadSuccess = false
        await withTaskGroup(of: Bool.self) { group in
            for jid in visibleMultiWorkspaces {
                group.addTask {
                    await resyncWorkspaceWorkItems(workspaceJid: jid, store: store, client: client)
                    return await MainActor.run { store.sharedData.workItemsStore.workspaceErrors[jid] == nil }
                }
            }
            for await ok in group {
                if ok { hadSuccess = true } else { hadFailure = true }
            }
        }
        guard !Task.isCancelled else { return .cancelled }
        if hadFailure { return hadSuccess ? .partialFailure : .failed }
        return hadSuccess ? .fetchedFresh : .reusedCache
    }

    static func resyncWorkspaceWorkItems(
        workspaceJid jid: String,
        store: AppStore,
        client: HappyClawAPIClient
    ) async {
        guard !Task.isCancelled else { return }
        if let account = store.accountSession, !account.isClosed {
            await account.loadWorkspaceWorkItems(workspaceJid: jid, force: true)
        } else {
            await store.sharedData.workItemsStore.loadWorkspace(
                jid,
                force: true,
                scope: store.taskScope,
                client: client,
                canLoad: { [weak store] in
                    guard let store, store.taskScope.isActive else { return false }
                    return store.apiClient === client
                        && store.currentUser?.role != "guest"
                        && store.workspaces.first(where: { $0.jid == jid })?.workMode == "multi"
                },
                onUnauthorized: { [weak store] in
                    _ = store?.closeAccountSession(reason: .expired, authError: "登录已失效，请重新登录。")
                }
            )
        }
    }
}
