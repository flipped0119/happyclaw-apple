import Foundation
import HappyClawKit

/// Process-wide callbacks (APNs, network path) that must reach whichever account is current. They
/// capture the environment weakly and resolve `currentSession.owner` on every call instead of
/// capturing a fixed store, so a replaced session is picked up automatically.
extension AppEnvironment {
    func wireProcessEntryPoints(observeNetworkPath: Bool) {
        wireAPNsCallbacks()
        guard observeNetworkPath else { return }
        HCNetworkPathMonitor.shared.start { [weak self] in
            guard let owner = self?.currentSession.owner else { return }
            Task { @MainActor in
                await owner.handleNetworkPathRestored()
            }
        }
    }

    private func wireAPNsCallbacks() {
        APNsPushCenter.shared.onTokenReceived = { [weak self] tokenHex in
            Task { @MainActor [weak self] in
                await self?.currentSession.owner?.syncAPNsTokenToServer(tokenHex)
            }
        }
        APNsPushCenter.shared.onDeepLinkTapped = { [weak self] target in
            Task { @MainActor [weak self] in
                guard let owner = self?.currentSession.owner else { return }
                let targetStore = owner.preferredWindowStore ?? owner
                if let sid = target.sessionId, !sid.isEmpty {
                    await targetStore.performSystemRoute(.session(workspace: target.workspaceJid, id: sid))
                    return
                }
                if case .connected = targetStore.connectionState {
                    let generation = targetStore.loginGeneration
                    if targetStore.sessionsByWorkspace[target.workspaceJid]?.isEmpty != false {
                        await targetStore.refreshSessions(workspaceJid: target.workspaceJid)
                    }
                    guard targetStore.isCurrentGeneration(generation) else { return }
                }
                if let first = targetStore.sessionsByWorkspace[target.workspaceJid]?.first {
                    await targetStore.performSystemRoute(.session(workspace: target.workspaceJid, id: first.id))
                } else {
                    await targetStore.performSystemRoute(.tab(.chat))
                }
            }
        }
    }
}
