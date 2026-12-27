import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawDemo
@testable import HappyClawFeatures
import HappyClawKit
import Testing

/// Opening a conversation must never paint a blank page: a session with nothing known shows the
/// loading placeholder from the first frame, and the list that receives its first page is a fresh
/// scroll surface that lands on the newest message natively.
@Suite("ChatOpeningPhase")
@MainActor
struct ChatOpeningPhaseTests {
    @Test func loadingOnlyWhileNothingIsKnown() {
        #expect(ChatOpeningPhase.resolve(isLoading: true, hasMessages: false) == .loading)
        #expect(ChatOpeningPhase.resolve(isLoading: true, hasMessages: true) == .content)
        #expect(ChatOpeningPhase.resolve(isLoading: false, hasMessages: false) == .content)
        #expect(ChatOpeningPhase.resolve(isLoading: false, hasMessages: true) == .content)
    }

    @Test func firstPageRemountsTheScrollSurface() {
        let placeholder = ChatOpeningPhase.surfaceIdentity(sessionKey: "ws#agent:a", surfaceToken: 0, phase: .loading)
        let content = ChatOpeningPhase.surfaceIdentity(sessionKey: "ws#agent:a", surfaceToken: 0, phase: .content)
        #expect(placeholder != content)
        // Recovery remounts and session switches still produce distinct surfaces.
        #expect(content != ChatOpeningPhase.surfaceIdentity(sessionKey: "ws#agent:a", surfaceToken: 1, phase: .content))
        #expect(content != ChatOpeningPhase.surfaceIdentity(sessionKey: "ws#agent:b", surfaceToken: 0, phase: .content))
        // Same inputs, same surface: later messages must not remount the list.
        #expect(content == ChatOpeningPhase.surfaceIdentity(sessionKey: "ws#agent:a", surfaceToken: 0, phase: .content))
    }

    @Test func slowSessionLoadShowsPlaceholderThenContent() async throws {
        let suite = "ChatOpeningPhaseTests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let hub = DemoHub(configuration: .init(replyStepDelayMs: 0, longHistoryCount: 30, messageReadLatencyMs: 200))
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false, enableWebSocket: false)
        store.enterDemoMode(hub: hub)
        let workspaceJid = try #require(store.selectedWorkspaceJid)
        let primary = try #require(store.selectedSessionId)
        let other = try #require(store.sessionsByWorkspace[workspaceJid]?.first(where: { $0.id != primary })?.id)
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: other)
        #expect(store.messagesBySessionKey[key] == nil)

        // The synchronous half of a list tap sets the loading flag before any network I/O, so the
        // first frame paints the placeholder; the (slowed) load then delivers the first page.
        _ = store.applySessionSelection(workspaceJid: workspaceJid, sessionId: other, switchToChat: false)
        #expect(store.loadingMessageKeys.contains(key))
        #expect(ChatOpeningPhase.resolve(
            isLoading: store.loadingMessageKeys.contains(key),
            hasMessages: !(store.messagesBySessionKey[key] ?? []).isEmpty
        ) == .loading)

        await store.loadSessionContent(workspaceJid: workspaceJid, sessionId: other, key: key)
        #expect(!store.loadingMessageKeys.contains(key))
        #expect((store.messagesBySessionKey[key] ?? []).count >= 30)
        #expect(ChatOpeningPhase.resolve(
            isLoading: store.loadingMessageKeys.contains(key),
            hasMessages: !(store.messagesBySessionKey[key] ?? []).isEmpty
        ) == .content)
    }
}
