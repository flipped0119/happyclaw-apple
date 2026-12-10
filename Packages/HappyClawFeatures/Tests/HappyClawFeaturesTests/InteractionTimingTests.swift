import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private final class TimingTestCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?
    func save(_ credentials: ServerCredentials) throws { lock.withLock { stored = credentials } }
    func load() -> ServerCredentials? { lock.withLock { stored } }
    func clear() { lock.withLock { stored = nil } }
}

@Suite("HCInteractionTiming Signposts & Policies (#141)", .serialized)
@MainActor
struct InteractionTimingTests {
    private func makeIsolatedEnvironment() throws -> (env: AppEnvironment, defaults: UserDefaults, suite: String) {
        let suite = "io.happyclaw.tests.timing.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let env = AppEnvironment(
            keychain: TimingTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            enableMessageDiskCache: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        return (env, defaults, suite)
    }
    @Test("All four Stage 2 signpost intervals expose canonical raw names, budgets, and max-age thresholds")
    func interactionNamesAndBudgets() {
        #expect(HCInteractionTiming.Interaction.inspectorOpen.rawValue == "inspector_open")
        #expect(HCInteractionTiming.Interaction.sessionOpen.rawValue == "session_open")
        #expect(HCInteractionTiming.Interaction.messageSend.rawValue == "message_send")
        #expect(HCInteractionTiming.Interaction.foregroundResume.rawValue == "foreground_resume")

        #expect(HCInteractionTiming.Interaction.inspectorOpen.budgetMs == 100)
        #expect(HCInteractionTiming.Interaction.sessionOpen.budgetMs == 100)
        #expect(HCInteractionTiming.Interaction.messageSend.budgetMs == 100)
        #expect(HCInteractionTiming.Interaction.foregroundResume.budgetMs == 300)

        #expect(HCInteractionTiming.Interaction.inspectorOpen.maxAgeSeconds == 5.0)
        #expect(HCInteractionTiming.Interaction.sessionOpen.maxAgeSeconds == 5.0)
        #expect(HCInteractionTiming.Interaction.messageSend.maxAgeSeconds == 5.0)
        #expect(HCInteractionTiming.Interaction.foregroundResume.maxAgeSeconds == 6.0)
    }

    #if DEBUG
    @Test("begin -> end records deterministic duration and clears pending state across all interactions")
    func beginAndEndRecordsDuration() {
        HCInteractionTiming.resetForTesting()
        defer { HCInteractionTiming.resetForTesting() }

        var now: CFTimeInterval = 100.0
        HCInteractionTiming.monotonicNow = { now }

        for interaction in HCInteractionTiming.Interaction.allCases {
            #expect(!HCInteractionTiming.isPending(interaction))
            #expect(HCInteractionTiming.end(interaction) == nil)

            HCInteractionTiming.begin(interaction)
            #expect(HCInteractionTiming.isPending(interaction))

            now += 0.042
            let duration = HCInteractionTiming.end(interaction)
            #expect(duration != nil)
            #expect(abs((duration ?? 0) - 42.0) < 0.001)
            #expect(!HCInteractionTiming.isPending(interaction))
            #expect(HCInteractionTiming.lastCompletedDurationMs[interaction] == duration)
            #expect(HCInteractionTiming.lastCompletedDurationMs(for: interaction) == duration)
        }
    }

    @Test("cancel closes an in-flight interval without recording a completed sample")
    func cancelDiscardsInFlightInterval() {
        HCInteractionTiming.resetForTesting()
        defer { HCInteractionTiming.resetForTesting() }

        HCInteractionTiming.begin(.messageSend)
        #expect(HCInteractionTiming.isPending(.messageSend))

        HCInteractionTiming.cancel(.messageSend)
        #expect(!HCInteractionTiming.isPending(.messageSend))
        #expect(HCInteractionTiming.lastCompletedDurationMs[.messageSend] == nil)
        #expect(HCInteractionTiming.end(.messageSend) == nil)
    }

    @Test("Superseding begin replaces an active interval cleanly and endAfterFirstFrame resolves on next turn")
    func supersedeAndEndAfterFirstFrame() async {
        HCInteractionTiming.resetForTesting()
        defer { HCInteractionTiming.resetForTesting() }

        // Calling endAfterFirstFrame without a pending interval is a safe no-op.
        HCInteractionTiming.endAfterFirstFrame(.sessionOpen, scope: "scene-a")
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .sessionOpen, scope: "scene-a") == nil)

        HCInteractionTiming.begin(.sessionOpen, scope: "scene-a")
        HCInteractionTiming.begin(.sessionOpen, scope: "scene-a")
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: "scene-a"))

        HCInteractionTiming.endAfterFirstFrame(.sessionOpen, scope: "scene-a")
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }

        #expect(!HCInteractionTiming.isPending(.sessionOpen, scope: "scene-a"))
        #expect((HCInteractionTiming.lastCompletedDurationMs(for: .sessionOpen, scope: "scene-a") ?? -1) >= 0)
    }

    @Test("Multi-window scopes isolate concurrent intervals and cancelAll(inScope:) leaves sibling windows intact")
    func multiWindowScopeIsolation() {
        HCInteractionTiming.resetForTesting()
        defer { HCInteractionTiming.resetForTesting() }

        var now: CFTimeInterval = 250.0
        HCInteractionTiming.monotonicNow = { now }

        HCInteractionTiming.begin(.sessionOpen, scope: "window-1")
        HCInteractionTiming.begin(.messageSend, scope: "window-1")
        now += 0.015
        HCInteractionTiming.begin(.sessionOpen, scope: "window-2")

        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: "window-1"))
        #expect(HCInteractionTiming.isPending(.messageSend, scope: "window-1"))
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: "window-2"))

        // Closing or locking window-1 must cancel only window-1's intervals.
        HCInteractionTiming.cancelAll(inScope: "window-1")
        #expect(!HCInteractionTiming.isPending(.sessionOpen, scope: "window-1"))
        #expect(!HCInteractionTiming.isPending(.messageSend, scope: "window-1"))
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: "window-2"))

        now += 0.025
        let window2Duration = HCInteractionTiming.end(.sessionOpen, scope: "window-2")
        #expect(abs((window2Duration ?? 0) - 25.0) < 0.001)
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .sessionOpen, scope: "window-1") == nil)
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .sessionOpen, scope: "window-2") == window2Duration)
    }

    @Test("Stale intervals exceeding maxAgeSeconds expire cleanly without polluting lastCompletedDurationMs")
    func staleIntervalExpiresWithoutPollutingSamples() {
        HCInteractionTiming.resetForTesting()
        defer { HCInteractionTiming.resetForTesting() }

        var now: CFTimeInterval = 500.0
        HCInteractionTiming.monotonicNow = { now }

        // First record a valid 30ms sample.
        HCInteractionTiming.begin(.messageSend, scope: "scene-1")
        now += 0.030
        let baseline = HCInteractionTiming.end(.messageSend, scope: "scene-1")
        #expect(abs((baseline ?? 0) - 30.0) < 0.001)

        // Exact maxAgeSeconds boundary (5.0s for messageSend) is still valid; negative clock jitter clamps to 0.
        HCInteractionTiming.begin(.messageSend, scope: "scene-1")
        now -= 0.010
        #expect(HCInteractionTiming.end(.messageSend, scope: "scene-1") == 0.0)

        HCInteractionTiming.begin(.messageSend, scope: "scene-1")
        now += 5.0
        let exactBoundary = HCInteractionTiming.end(.messageSend, scope: "scene-1")
        #expect(abs((exactBoundary ?? 0) - 5000.0) < 0.001)

        // Next begin a hanging interval that outlives maxAgeSeconds (5.001s > 5.0s for messageSend).
        HCInteractionTiming.begin(.messageSend, scope: "scene-1")
        now += 5.001
        let expiredResult = HCInteractionTiming.end(.messageSend, scope: "scene-1")

        #expect(expiredResult == nil)
        #expect(!HCInteractionTiming.isPending(.messageSend, scope: "scene-1"))
        // Previous valid sample remains uncorrupted rather than overwritten with >5,000 ms.
        #expect(HCInteractionTiming.lastCompletedDurationMs[.messageSend] == exactBoundary)
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .messageSend, scope: "scene-1") == exactBoundary)
    }

    @Test("SceneSession disconnect, rebind, and app-lock dismissal cancel pending timing only for that scene")
    func sceneSessionLifecycleCancelsOwnTimingScope() throws {
        HCInteractionTiming.resetForTesting()
        defer { HCInteractionTiming.resetForTesting() }

        let (env, defaults, suite) = try makeIsolatedEnvironment()
        defer { defaults.removePersistentDomain(forName: suite) }

        let sceneA = env.makeSceneSession(isMainWindow: true)
        let sceneB = env.makeSceneSession(isMainWindow: false)

        HCInteractionTiming.begin(.inspectorOpen, scope: sceneA.timingScope)
        HCInteractionTiming.begin(.sessionOpen, scope: sceneB.timingScope)
        sceneA.dismissTransientOverlaysForAppLock()
        #expect(!HCInteractionTiming.isPending(.inspectorOpen, scope: sceneA.timingScope))
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: sceneB.timingScope))

        HCInteractionTiming.begin(.messageSend, scope: sceneA.timingScope)
        sceneA.rebind(to: nil)
        #expect(!HCInteractionTiming.isPending(.messageSend, scope: sceneA.timingScope))
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: sceneB.timingScope))

        HCInteractionTiming.begin(.foregroundResume, scope: sceneA.timingScope)
        _ = HCInteractionTiming.end(.foregroundResume, scope: sceneA.timingScope)
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .foregroundResume, scope: sceneA.timingScope) != nil)
        HCInteractionTiming.begin(.foregroundResume, scope: sceneA.timingScope)
        sceneA.disconnect()
        #expect(!HCInteractionTiming.isPending(.foregroundResume, scope: sceneA.timingScope))
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .foregroundResume, scope: sceneA.timingScope) == nil)
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: sceneB.timingScope))

        _ = HCInteractionTiming.end(.sessionOpen, scope: sceneB.timingScope)
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .sessionOpen, scope: sceneB.timingScope) != nil)
        sceneB.disconnect()
        #expect(!HCInteractionTiming.isPending(.sessionOpen, scope: sceneB.timingScope))
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .sessionOpen, scope: sceneB.timingScope) == nil)
    }

    @Test("SceneSession.openSessionFromUserAction and openCompactSessionFromUserAction scope and cancel cleanly")
    func openSessionFromUserActionScoping() async throws {
        HCInteractionTiming.resetForTesting()
        defer { HCInteractionTiming.resetForTesting() }

        let (env, defaults, suite) = try makeIsolatedEnvironment()
        defer { defaults.removePersistentDomain(forName: suite) }

        let scene = env.makeSceneSession(isMainWindow: true)
        defer { scene.disconnect() }

        let openTask = scene.openSessionFromUserAction(workspaceJid: "ws-1", sessionId: "s-1", switchToChat: true)
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: scene.timingScope))

        await openTask.value
        #expect(scene.selectedWorkspaceJid == "ws-1")
        #expect(scene.selectedSessionId == "s-1")
        #expect(scene.pendingOpenChatDetail)
        _ = HCInteractionTiming.end(.sessionOpen, scope: scene.timingScope)
        #expect(!HCInteractionTiming.isPending(.sessionOpen, scope: scene.timingScope))

        // Tapping the already-selected session does not start a dangling sessionOpen interval.
        let repeatTask = scene.openSessionFromUserAction(workspaceJid: "ws-1", sessionId: "s-1")
        #expect(!HCInteractionTiming.isPending(.sessionOpen, scope: scene.timingScope))
        await repeatTask.value

        // Compact NavigationStack tap begins sessionOpen when pushing detail even if already selected,
        // and stays idle when neither pushing nor switching sessions.
        scene.openCompactSessionFromUserAction(
            workspaceJid: "ws-1",
            sessionId: "s-1",
            willPushNavigationDetail: false
        )
        #expect(!HCInteractionTiming.isPending(.sessionOpen, scope: scene.timingScope))

        scene.openCompactSessionFromUserAction(
            workspaceJid: "ws-1",
            sessionId: "s-1",
            willPushNavigationDetail: true
        )
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: scene.timingScope))
        _ = HCInteractionTiming.end(.sessionOpen, scope: scene.timingScope)

        // Cancelling the spawned switch task before completion cancels the scoped sessionOpen interval.
        let cancelledTask = scene.openSessionFromUserAction(workspaceJid: "ws-1", sessionId: "s-2")
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: scene.timingScope))
        cancelledTask.cancel()
        await cancelledTask.value
        #expect(!HCInteractionTiming.isPending(.sessionOpen, scope: scene.timingScope))
    }

    @Test("Generation token protects a superseding interval from stale async cancel, end, and endAfterFirstFrame")
    func supersedingTokenProtectsNewIntervalFromStaleCancelAndEndAfterFirstFrame() async {
        HCInteractionTiming.resetForTesting()
        defer { HCInteractionTiming.resetForTesting() }

        var now: CFTimeInterval = 800.0
        HCInteractionTiming.monotonicNow = { now }

        let token1 = HCInteractionTiming.begin(.sessionOpen, scope: "scene-token")
        // Schedule first-frame completion for token1 before token2 supersedes it.
        HCInteractionTiming.endAfterFirstFrame(.sessionOpen, scope: "scene-token", matchingToken: token1)

        now += 0.010
        let token2 = HCInteractionTiming.begin(.sessionOpen, scope: "scene-token")
        #expect(token2 != token1)
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: "scene-token"))

        // Stale task cleanup from token1 must be ignored once token2 is active.
        HCInteractionTiming.cancel(.sessionOpen, scope: "scene-token", matchingToken: token1)
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: "scene-token"))
        #expect(HCInteractionTiming.end(.sessionOpen, scope: "scene-token", matchingToken: token1) == nil)
        HCInteractionTiming.endAfterFirstFrame(.sessionOpen, scope: "scene-token", matchingToken: token1)

        // Drain the main queue turn so token1's earlier queued endAfterFirstFrame executes and no-ops.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: "scene-token"))
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .sessionOpen, scope: "scene-token") == nil)

        now += 0.035
        let duration2 = HCInteractionTiming.end(.sessionOpen, scope: "scene-token", matchingToken: token2)
        #expect(abs((duration2 ?? 0) - 35.0) < 0.001)
        #expect(!HCInteractionTiming.isPending(.sessionOpen, scope: "scene-token"))
    }
    #endif

    @Test("Foreground resume policy handles cold launch, inactive->active resume, direct active resume, and abort")
    func foregroundResumePolicyStateMachine() {
        var wasInBackground = false

        // Cold launch (.inactive -> .active) must not trigger foregroundResume.
        #expect(
            HCInteractionTimingPolicy.evaluateForegroundPhaseChange(
                newPhase: .inactive,
                wasInBackground: &wasInBackground,
                isPending: false
            ) == .none
        )
        #expect(!wasInBackground)
        #expect(
            HCInteractionTimingPolicy.evaluateForegroundPhaseChange(
                newPhase: .active,
                wasInBackground: &wasInBackground,
                isPending: false
            ) == .none
        )

        // Entering background marks wasInBackground without starting timing.
        #expect(
            HCInteractionTimingPolicy.evaluateForegroundPhaseChange(
                newPhase: .background,
                wasInBackground: &wasInBackground,
                isPending: false
            ) == .none
        )
        #expect(wasInBackground)

        // Standard iOS resume: background -> inactive begins, repeated inactive while pending does nothing, inactive -> active ends after first frame.
        #expect(
            HCInteractionTimingPolicy.evaluateForegroundPhaseChange(
                newPhase: .inactive,
                wasInBackground: &wasInBackground,
                isPending: false
            ) == .begin
        )
        #expect(
            HCInteractionTimingPolicy.evaluateForegroundPhaseChange(
                newPhase: .inactive,
                wasInBackground: &wasInBackground,
                isPending: true
            ) == .none
        )
        #expect(
            HCInteractionTimingPolicy.evaluateForegroundPhaseChange(
                newPhase: .active,
                wasInBackground: &wasInBackground,
                isPending: true
            ) == .endAfterFirstFrame
        )
        #expect(!wasInBackground)

        // Aborted resume: background -> inactive (begins) -> background (cancels).
        _ = HCInteractionTimingPolicy.evaluateForegroundPhaseChange(
            newPhase: .background,
            wasInBackground: &wasInBackground,
            isPending: false
        )
        #expect(
            HCInteractionTimingPolicy.evaluateForegroundPhaseChange(
                newPhase: .inactive,
                wasInBackground: &wasInBackground,
                isPending: false
            ) == .begin
        )
        #expect(
            HCInteractionTimingPolicy.evaluateForegroundPhaseChange(
                newPhase: .background,
                wasInBackground: &wasInBackground,
                isPending: true
            ) == .cancel
        )
        #expect(wasInBackground)

        // Direct background -> active transition (skipping .inactive) begins and schedules first-frame end.
        #expect(
            HCInteractionTimingPolicy.evaluateForegroundPhaseChange(
                newPhase: .active,
                wasInBackground: &wasInBackground,
                isPending: false
            ) == .beginAndEndAfterFirstFrame
        )
        #expect(!wasInBackground)
    }

    @Test("Message send policy distinguishes user tail bubble, queued follow-up, failed send, and outbox-retry no-new-tail send")
    func messageSendPolicyBranches() {
        // Tail change only ends messageSend for a new user bubble (isFromMe == false), never an assistant reply (isFromMe == true) or nil tail.
        #expect(
            HCInteractionTimingPolicy.shouldEndMessageSendOnTailChange(
                oldTailId: nil,
                newTailId: "m1",
                newTailIsFromAssistant: false
            )
        )
        #expect(
            HCInteractionTimingPolicy.shouldEndMessageSendOnTailChange(
                oldTailId: "m1",
                newTailId: "m2",
                newTailIsFromAssistant: false
            )
        )
        #expect(
            !HCInteractionTimingPolicy.shouldEndMessageSendOnTailChange(
                oldTailId: "m1",
                newTailId: "m2",
                newTailIsFromAssistant: true
            )
        )
        #expect(
            !HCInteractionTimingPolicy.shouldEndMessageSendOnTailChange(
                oldTailId: "m1",
                newTailId: "m2",
                newTailIsFromAssistant: nil
            )
        )
        #expect(
            !HCInteractionTimingPolicy.shouldEndMessageSendOnTailChange(
                oldTailId: "m1",
                newTailId: nil,
                newTailIsFromAssistant: false
            )
        )
        #expect(
            !HCInteractionTimingPolicy.shouldEndMessageSendOnTailChange(
                oldTailId: "m1",
                newTailId: "m1",
                newTailIsFromAssistant: false
            )
        )

        // Follow-up count only ends when growing.
        #expect(HCInteractionTimingPolicy.shouldEndMessageSendOnFollowUpCountChange(oldCount: 0, newCount: 1))
        #expect(!HCInteractionTimingPolicy.shouldEndMessageSendOnFollowUpCountChange(oldCount: 1, newCount: 1))
        #expect(!HCInteractionTimingPolicy.shouldEndMessageSendOnFollowUpCountChange(oldCount: 2, newCount: 1))

        // Post-send cancellation:
        // 1. Optimistic user tail message inserted -> do NOT cancel (first-frame end handles it).
        #expect(
            !HCInteractionTimingPolicy.shouldCancelMessageSendAfterCompletion(
                didSend: true,
                priorTailId: "m1",
                currentTailId: "m2",
                currentTailIsFromAssistant: false,
                priorFollowUpCount: 0,
                currentFollowUpCount: 0
            )
        )
        // 2. Queued follow-up pill inserted -> do NOT cancel.
        #expect(
            !HCInteractionTimingPolicy.shouldCancelMessageSendAfterCompletion(
                didSend: true,
                priorTailId: "m1",
                currentTailId: "m1",
                currentTailIsFromAssistant: false,
                priorFollowUpCount: 0,
                currentFollowUpCount: 1
            )
        )
        // 3. Guard-rejected / failed send -> MUST cancel even if a background WebSocket message changed the tail.
        #expect(
            HCInteractionTimingPolicy.shouldCancelMessageSendAfterCompletion(
                didSend: false,
                priorTailId: "m1",
                currentTailId: "m2",
                currentTailIsFromAssistant: false,
                priorFollowUpCount: 0,
                currentFollowUpCount: 1
            )
        )
        // 4. Outbox-head retry / dedup path where didSend == true but neither user tail nor follow-up count grew -> MUST cancel so interval cannot dangle.
        #expect(
            HCInteractionTimingPolicy.shouldCancelMessageSendAfterCompletion(
                didSend: true,
                priorTailId: "pending-1",
                currentTailId: "pending-1",
                currentTailIsFromAssistant: false,
                priorFollowUpCount: 1,
                currentFollowUpCount: 1
            )
        )
        // 5. Concurrent assistant reply arrived during outbox retry (currentTailIsFromAssistant == true) or cleared history (currentTailId == nil) -> MUST cancel.
        #expect(
            HCInteractionTimingPolicy.shouldCancelMessageSendAfterCompletion(
                didSend: true,
                priorTailId: "pending-1",
                currentTailId: "assistant-2",
                currentTailIsFromAssistant: true,
                priorFollowUpCount: 0,
                currentFollowUpCount: 0
            )
        )
        #expect(
            HCInteractionTimingPolicy.shouldCancelMessageSendAfterCompletion(
                didSend: true,
                priorTailId: "pending-1",
                currentTailId: nil,
                currentTailIsFromAssistant: false,
                priorFollowUpCount: 0,
                currentFollowUpCount: 0
            )
        )
    }

    @Test("Session open policy begins only on real navigation/selection changes and cancels on cancelled or closed switches")
    func sessionOpenPolicyBranches() {
        #expect(
            !HCInteractionTimingPolicy.shouldBeginSessionOpen(
                currentWorkspaceJid: "ws-1",
                currentSessionId: "s-1",
                targetWorkspaceJid: "ws-1",
                targetSessionId: "s-1"
            )
        )
        #expect(
            HCInteractionTimingPolicy.shouldBeginSessionOpen(
                currentWorkspaceJid: "ws-1",
                currentSessionId: "s-1",
                targetWorkspaceJid: "ws-1",
                targetSessionId: "s-1",
                pushesCompactNavigationDetail: true
            )
        )
        #expect(
            HCInteractionTimingPolicy.shouldBeginSessionOpen(
                currentWorkspaceJid: "ws-1",
                currentSessionId: "s-1",
                targetWorkspaceJid: "ws-1",
                targetSessionId: "s-2"
            )
        )
        #expect(
            HCInteractionTimingPolicy.shouldBeginSessionOpen(
                currentWorkspaceJid: "ws-1",
                currentSessionId: "s-1",
                targetWorkspaceJid: "ws-2",
                targetSessionId: "s-1"
            )
        )

        #expect(
            HCInteractionTimingPolicy.didEstablishTargetSession(
                isTaskCancelled: false,
                isAccountClosed: false,
                currentWorkspaceJid: "ws-1",
                currentSessionId: "s-2",
                targetWorkspaceJid: "ws-1",
                targetSessionId: "s-2"
            )
        )
        #expect(
            !HCInteractionTimingPolicy.didEstablishTargetSession(
                isTaskCancelled: true,
                isAccountClosed: false,
                currentWorkspaceJid: "ws-1",
                currentSessionId: "s-2",
                targetWorkspaceJid: "ws-1",
                targetSessionId: "s-2"
            )
        )
        #expect(
            !HCInteractionTimingPolicy.didEstablishTargetSession(
                isTaskCancelled: false,
                isAccountClosed: true,
                currentWorkspaceJid: "ws-1",
                currentSessionId: "s-2",
                targetWorkspaceJid: "ws-1",
                targetSessionId: "s-2"
            )
        )
        #expect(
            !HCInteractionTimingPolicy.didEstablishTargetSession(
                isTaskCancelled: false,
                isAccountClosed: false,
                currentWorkspaceJid: "ws-1",
                currentSessionId: "s-3",
                targetWorkspaceJid: "ws-1",
                targetSessionId: "s-2"
            )
        )
        #expect(
            !HCInteractionTimingPolicy.didEstablishTargetSession(
                isTaskCancelled: false,
                isAccountClosed: false,
                currentWorkspaceJid: "ws-2",
                currentSessionId: "s-2",
                targetWorkspaceJid: "ws-1",
                targetSessionId: "s-2"
            )
        )
    }
}
