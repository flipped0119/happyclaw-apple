import Foundation
import HappyClawCore
import HappyClawKit

/// The pre-#109 resume handlers, copied verbatim. Reached only when the rollback switch
/// `hc.sync.legacyResume` (`AppResumeController.legacyResumeDefaultsKey`) is set at launch.
/// The switch ships in exactly one TestFlight build; the next build deletes it and this file.
@MainActor
extension AppStore {
    func legacyHandleAppDidBecomeActive() async {
        let generation = loginGeneration
        #if DEBUG
        if isDemoMode, ProcessInfo.processInfo.arguments.contains("--demo-live-resume") {
            await simulateDemoLiveResume(reconciles: 2)
            return
        }
        #endif
        guard case .connected = connectionState, !isDemoMode else { return }

        if isLiveBootstrapPending {
            let completed = await completePendingLiveBootstrapIfNeeded()
            guard self.isCurrentGeneration(generation) else { return }
            if completed {
                sharedData.resume.legacyLastActiveRefreshAt = ContinuousClock.now
                foregroundInboxTask?.cancel()
                foregroundInboxTask = Task { [weak self] in
                    guard let self, self.isCurrentGeneration(generation) else { return }
                    await self.refreshInbox()
                }
                schedulePendingOutboxDrain(resetRetryBudget: true)
            }
            return
        }

        let now = ContinuousClock.now
        if let last = sharedData.resume.legacyLastActiveRefreshAt, now - last < .seconds(2) { return }
        sharedData.resume.legacyLastActiveRefreshAt = now

        if let ws = wsClient {
            await ws.forceReconnect()
            guard self.isCurrentGeneration(generation) else { return }
        }

        // The inbox sweeps every workspace; never make the visible session wait for it.
        // Keep a handle so a newer resume or an identity change cancels the previous sweep.
        foregroundInboxTask?.cancel()
        foregroundInboxTask = Task { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            await self.refreshInbox()
        }
        guard isCurrentGeneration(generation), let client = apiClient else { return }
        if let key = activeSessionKey {
            let (wsJid, sid) = SessionAddress.split(key)
            if let sid {
                let liveGen = currentLiveMessageGen(for: key)
                async let messagesTask = try? client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid)
                async let followUpsTask = try? client.fetchFollowUps(chatJid: key)
                async let contextTask = try? client.fetchContextUsage(workspaceJid: wsJid, sessionId: sid)

                if let page = await messagesTask {
                    guard self.isCurrentGeneration(generation) else { return }
                    // Preserve already-confirmed live messages if foreground resume receives an
                    // empty page; still reconcile when replacing unconfirmed disk-cache placeholders.
                    if !page.messages.isEmpty || !(cachePlaceholderIdsBySessionKey[key]?.isEmpty ?? true) {
                        _ = reconcileLatestMessagesPage(
                            fresh: page.messages,
                            hasMore: page.hasMore,
                            for: key,
                            startedAtLiveGen: liveGen
                        )
                    }
                }
                if let items = await followUpsTask {
                    guard self.isCurrentGeneration(generation) else { return }
                    followUpsBySessionKey[key] = items
                    syncFollowUpContentIntoMessages(chatJid: key, items: items)
                }
                if let ctx = await contextTask {
                    guard self.isCurrentGeneration(generation) else { return }
                    contextUsageBySessionKey[key] = ctx
                }
            }
        }
        schedulePendingOutboxDrain(resetRetryBudget: true)
    }

    func legacySocketConnected() {
        let generation = loginGeneration
        scheduleSocketSyncTask { [weak self] in
            guard let self, self.isCurrentGeneration(generation) else { return }
            await self.refreshInbox()
        }
        if !isDemoMode, let key = activeSessionKey, let client = apiClient {
            let (wsJid, sid) = SessionAddress.split(key)
            if let sid {
                scheduleSocketSyncTask { [weak self] in
                    guard let self, !Task.isCancelled, self.apiClient === client else { return }
                    let liveGen = self.currentLiveMessageGen(for: key)
                    async let messagesTask = try? client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid)
                    async let followUpsTask = try? client.fetchFollowUps(chatJid: key)
                    async let contextTask = try? client.fetchContextUsage(workspaceJid: wsJid, sessionId: sid)

                    if let page = await messagesTask,
                       !Task.isCancelled, self.apiClient === client, self.isCurrentGeneration(generation) {
                        if !page.messages.isEmpty || !(self.cachePlaceholderIdsBySessionKey[key]?.isEmpty ?? true) {
                            _ = self.reconcileLatestMessagesPage(
                                fresh: page.messages,
                                hasMore: page.hasMore,
                                for: key,
                                startedAtLiveGen: liveGen
                            )
                        }
                    }
                    if let items = await followUpsTask,
                       !Task.isCancelled, self.apiClient === client, self.isCurrentGeneration(generation) {
                        self.followUpsBySessionKey[key] = items
                        self.syncFollowUpContentIntoMessages(chatJid: key, items: items)
                    }
                    if let ctx = await contextTask,
                       !Task.isCancelled, self.apiClient === client, self.isCurrentGeneration(generation) {
                        self.contextUsageBySessionKey[key] = ctx
                    }
                }
            } else {
                scheduleSocketSyncTask { [weak self] in
                    guard let self, !Task.isCancelled, self.apiClient === client else { return }
                    await self.loadFollowUps(for: key)
                }
            }
        }
    }

    func legacySocketResumed(gap: Bool) {
        let generation = loginGeneration
        if gap, !isDemoMode, let key = activeSessionKey, let client = apiClient {
            let (wsJid, sid) = SessionAddress.split(key)
            if let sid {
                scheduleSocketSyncTask { [weak self] in
                    guard let self, !Task.isCancelled, self.apiClient === client else { return }
                    let liveGen = self.currentLiveMessageGen(for: key)
                    if let page = try? await client.fetchMessagesPage(workspaceJid: wsJid, sessionId: sid),
                       !Task.isCancelled, self.apiClient === client {
                        guard self.isCurrentGeneration(generation) else { return }
                        if !page.messages.isEmpty || !(self.cachePlaceholderIdsBySessionKey[key]?.isEmpty ?? true) {
                            _ = self.reconcileLatestMessagesPage(
                                fresh: page.messages,
                                hasMore: page.hasMore,
                                for: key,
                                startedAtLiveGen: liveGen
                            )
                        }
                    }
                }
            }
        }
    }
}
