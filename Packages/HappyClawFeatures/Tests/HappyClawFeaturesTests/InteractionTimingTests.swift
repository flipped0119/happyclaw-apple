import Foundation
import HappyClawCore
import HappyClawFeatureSupport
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

@Suite("SceneSession InteractionTiming Integration (#141)", .serialized)
@MainActor
struct InteractionTimingTests {
    private func makeIsolatedEnvironment() throws -> (env: AppEnvironment, defaults: UserDefaults, suite: String) {
        let suite = "io.happyclaw.tests.timing.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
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

    #if DEBUG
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
        #expect(HCInteractionTiming.lastCompletedDurationMs[.foregroundResume] != nil)
        HCInteractionTiming.begin(.foregroundResume, scope: sceneA.timingScope)
        sceneA.disconnect()
        #expect(!HCInteractionTiming.isPending(.foregroundResume, scope: sceneA.timingScope))
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .foregroundResume, scope: sceneA.timingScope) == nil)
        #expect(HCInteractionTiming.lastCompletedDurationMs[.foregroundResume] == nil)
        #expect(HCInteractionTiming.isPending(.sessionOpen, scope: sceneB.timingScope))

        _ = HCInteractionTiming.end(.sessionOpen, scope: sceneB.timingScope)
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .sessionOpen, scope: sceneB.timingScope) != nil)
        #expect(HCInteractionTiming.lastCompletedDurationMs[.sessionOpen] != nil)
        sceneB.disconnect()
        #expect(!HCInteractionTiming.isPending(.sessionOpen, scope: sceneB.timingScope))
        #expect(HCInteractionTiming.lastCompletedDurationMs(for: .sessionOpen, scope: sceneB.timingScope) == nil)
        #expect(HCInteractionTiming.lastCompletedDurationMs.isEmpty)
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
    #endif

    @Test("SceneSession.isLocalOutgoingTailMessage isolates local window draft from remote IM and sibling-window user echoes")
    func localOutgoingTailCorrelationIsolatesWindowsAndRemoteEchoes() throws {
        let (env, defaults, suite) = try makeIsolatedEnvironment()
        defer { defaults.removePersistentDomain(forName: suite) }

        let sceneA = env.makeSceneSession(isMainWindow: true)
        let sceneB = env.makeSceneSession(isMainWindow: false)
        defer {
            sceneA.disconnect()
            sceneB.disconnect()
        }

        let sessionKey = "ws-1#agent:s-1"
        let localPending = PendingOutgoingMessage(
            id: "cid-window-a",
            sessionKey: sessionKey,
            content: "from window A",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-10T00:00:00Z",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            isSending: true,
            originWindow: sceneA.id.rawValue
        )
        sceneA.store.pendingOutgoing[localPending.id] = localPending
        sceneA.lastSubmittedClientMessageId = localPending.id

        let optimisticBubble = localPending.message(sender: "u1", senderName: "Me")
        #expect(sceneA.isLocalOutgoingTailMessage(optimisticBubble))
        #expect(!sceneB.isLocalOutgoingTailMessage(optimisticBubble))

        // After server ACK removes pendingOutgoing entry, clientMessageId correlation still matches only sceneA.
        sceneA.store.pendingOutgoing.removeValue(forKey: localPending.id)
        let confirmedBubble = ChatMessage(
            id: "srv-msg-101",
            chatJid: sessionKey,
            sender: "u1",
            senderName: "Me",
            content: "from window A",
            timestamp: "2026-12-10T00:00:01Z",
            isFromMe: false,
            clientMessageId: "cid-window-a"
        )
        #expect(sceneA.isLocalOutgoingTailMessage(confirmedBubble))
        #expect(!sceneB.isLocalOutgoingTailMessage(confirmedBubble))

        // Remote IM or other-device user message (different/nil clientMessageId) and assistant replies never match.
        let remoteUserMessage = ChatMessage(
            id: "srv-msg-remote",
            chatJid: sessionKey,
            sender: "u1",
            senderName: "Me (Feishu)",
            content: "from IM channel",
            timestamp: "2026-12-10T00:00:02Z",
            isFromMe: false,
            clientMessageId: "cid-other-device"
        )
        let assistantMessage = ChatMessage(
            id: "srv-msg-bot",
            chatJid: sessionKey,
            sender: "bot",
            senderName: "HappyClaw",
            content: "reply",
            timestamp: "2026-12-10T00:00:03Z",
            isFromMe: true
        )
        #expect(!sceneA.isLocalOutgoingTailMessage(remoteUserMessage))
        #expect(!sceneA.isLocalOutgoingTailMessage(assistantMessage))
        #expect(!sceneA.isLocalOutgoingTailMessage(nil))

        // Account rebind clears lastSubmittedClientMessageId so stale correlation cannot leak.
        sceneA.rebind(to: nil)
        #expect(!sceneA.isLocalOutgoingTailMessage(confirmedBubble))
    }
}
