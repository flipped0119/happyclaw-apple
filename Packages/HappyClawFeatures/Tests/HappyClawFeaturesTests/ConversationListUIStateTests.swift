#if DEBUG
import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing

private final class ConversationListCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

private final class ConversationListLockStateStore: AppLockStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: HCAppLockState?

    init(_ state: HCAppLockState?) { self.state = state }
    func load() -> HCAppLockState? { lock.withLock { state } }
    func save(_ state: HCAppLockState) throws { lock.withLock { self.state = state } }
    func clear() { lock.withLock { state = nil } }
}

/// State behind the conversation list's scope menu and pinned section, previously only checked
/// through XCUITest (`HappyClawSessionPagingUITests`).
@Suite("Conversation list scope and pinned section", .serialized)
@MainActor
struct ConversationListScopeStateTests {
    private static let home = "web:home"
    private static let other = "web:other"
    private static let fixedNow = Date(timeIntervalSince1970: 1_796_774_400) // 2026-12-09 00:00:00Z
    private static var utc: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func makeStore() throws -> (AppStore, UserDefaults, String) {
        let suite = "io.happyclaw.conversation-list-scope.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let store = AppStore(
            keychain: ConversationListCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.workspaces = [
            WorkspaceGroup(jid: Self.home, name: "HappyClaw Home", folder: "home", isHome: true),
            WorkspaceGroup(jid: Self.other, name: "Other", folder: "other", isHome: false),
        ]
        let iso = ISO8601DateFormatter()
        func session(_ id: String, hoursAgo: Double, pinned: Bool = false) -> SessionInfo {
            let ts = iso.string(from: Self.fixedNow.addingTimeInterval(-hoursAgo * 3600))
            return SessionInfo(
                id: id,
                name: id,
                createdAt: ts,
                lastActiveAt: ts,
                pinnedAt: pinned ? iso.string(from: Self.fixedNow.addingTimeInterval(-86_400 * 30)) : nil
            )
        }
        store.sessionsByWorkspace = [
            // The pinned one is the least recently active: it leads only through the pinned section.
            Self.home: [session("home-recent", hoursAgo: 1), session("home-pinned", hoursAgo: 24 * 20, pinned: true)],
            Self.other: [session("other-recent", hoursAgo: 2), session("other-pinned", hoursAgo: 24 * 40, pinned: true)],
        ]
        return (store, defaults, suite)
    }

    private func sectionBuckets(_ model: SessionFeedModel) -> [SessionFeedGrouping.Bucket] {
        model.sync(now: Self.fixedNow, calendar: Self.utc)
        return model.renderedSections.map(\.bucket)
    }

    private func sessionIds(in bucket: SessionFeedGrouping.Bucket, _ model: SessionFeedModel) -> [String] {
        (model.renderedSections.first { $0.bucket == bucket }?.entries ?? []).compactMap { entry in
            if case .row(let row) = entry { return row.sessionId }
            return nil
        }
    }

    /// Replaces the "全部 leads with the pinned section" step of
    /// `HappyClawSessionPagingUITests.testSingleLineTopBarAndExhaustedAutoScroll`.
    @Test("The iOS card feed (promotePinned) leads 全部 with every workspace's pinned conversations")
    func allScopeCardFeedLeadsWithPinned() throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionFeedModel(store: store, promotePinned: true, userDefaults: defaults)
        model.start()

        #expect(model.scope == .all)
        #expect(model.scopeTitle == "对话")
        #expect(model.showsPinnedSection)
        let buckets = sectionBuckets(model)
        #expect(buckets.first == .pinned)
        #expect(SessionFeedGrouping.Bucket.pinned.rawValue == 0) // `chat-list-section-0`
        #expect(Set(sessionIds(in: .pinned, model)) == ["home-pinned", "other-pinned"])

        // Without promotion (Mac / iPad sidebar) pins fall into their time sections.
        let plain = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        plain.start()
        #expect(!sectionBuckets(plain).contains(.pinned))
    }

    /// Replaces `HappyClawSessionPagingUITests.testWorkspaceScopeMenuShowsWorkspacePinnedSection`.
    @Test("Picking a workspace in the scope menu leads with its pinned section; 全部 switches back")
    func workspaceScopeLeadsWithPinnedAndSwitchesBack() throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionFeedModel(store: store, promotePinned: false, userDefaults: defaults)
        model.start()
        #expect(!sectionBuckets(model).contains(.pinned))

        model.setScope(.workspace(Self.home))
        #expect(model.scope == .workspace(Self.home))
        #expect(model.scopeTitle == "HappyClaw Home")
        #expect(model.activeTargetWorkspace?.jid == Self.home)
        #expect(sectionBuckets(model).first == .pinned)
        #expect(sessionIds(in: .pinned, model) == ["home-pinned"])
        // Only this workspace's rows are listed.
        let allIds = model.renderedSections.flatMap { sessionIds(in: $0.bucket, model) }
        #expect(Set(allIds) == ["home-pinned", "home-recent"])

        model.setScope(.all)
        #expect(model.scope == .all)
        #expect(model.scopeTitle == "对话")
        #expect(!sectionBuckets(model).contains(.pinned))
        let allScopeIds = model.renderedSections.flatMap { sessionIds(in: $0.bucket, model) }
        #expect(Set(allScopeIds) == ["home-pinned", "home-recent", "other-pinned", "other-recent"])
    }

    @Test("The picked scope is restored on the next launch and falls back to 全部 when the workspace is gone")
    func scopeIsPersistedAndReconciled() throws {
        let (store, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = SessionFeedModel(store: store, userDefaults: defaults)
        first.start()
        first.setScope(.workspace(Self.other))

        let relaunched = SessionFeedModel(store: store, userDefaults: defaults)
        relaunched.start()
        #expect(relaunched.scope == .workspace(Self.other))
        #expect(relaunched.scopeTitle == "Other")

        store.workspaces.removeAll { $0.jid == Self.other }
        relaunched.reconcileScopeWithWorkspaces()
        #expect(relaunched.scope == .all)
    }
}

/// State behind the App Lock screen, previously only checked through XCUITest
/// (`HappyClawAppLockUITests.testRejectedAuthenticationKeepsChatHidden`).
@Suite("App Lock rejected authentication")
@MainActor
struct AppLockRejectedAuthenticationStateTests {
    private func makeCoordinator(
        outcomes: [AppLockCoordinator.AuthOutcome]
    ) throws -> (AppLockCoordinator, UserDefaults, String) {
        let suite = "io.happyclaw.app-lock-reject.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let store = ConversationListLockStateStore(HCAppLockState(enabled: true, delaySeconds: 0, lastActiveAt: nil))
        let queue = OutcomeQueue(outcomes)
        let coordinator = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: store,
            authenticator: { _ in await queue.next() }
        )
        return (coordinator, defaults, suite)
    }

    @Test("A rejected authentication keeps the app locked, says so, and a later success unlocks")
    func rejectedThenRetry() async throws {
        let (lock, defaults, suite) = try makeCoordinator(outcomes: [.failed, .failed, .succeeded])
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(lock.isEnabled)
        #expect(lock.isLocked) // launch with App Lock on starts on the lock screen

        var unlocks = 0
        let token = lock.addUnlockObserver { unlocks += 1 }
        defer { lock.removeUnlockObserver(token) }

        await lock.unlock()
        #expect(lock.isLocked)
        #expect(lock.isEnabled)
        #expect(!lock.isUnlocking)
        #expect(lock.lastError == "验证未通过，请重试")
        #expect(lock.effectiveIsLocked)

        await lock.unlock()
        #expect(lock.isLocked)
        #expect(lock.lastError == "验证未通过，请重试")
        #expect(unlocks == 0)

        await lock.unlock()
        #expect(!lock.isLocked)
        #expect(lock.lastError == nil)
        #expect(unlocks == 1)
    }
}

private actor OutcomeQueue {
    private var outcomes: [AppLockCoordinator.AuthOutcome]
    init(_ outcomes: [AppLockCoordinator.AuthOutcome]) { self.outcomes = outcomes }
    func next() -> AppLockCoordinator.AuthOutcome {
        outcomes.isEmpty ? .failed : outcomes.removeFirst()
    }
}
#endif
