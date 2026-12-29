import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

@MainActor
enum AppLockActionGate {
    // Ordinary background sync shares these refresh methods and must remain independent of UI lock.
    @TaskLocal static var enforcesExternalContinuationLock = false

    static func withExternalLockGuard<T: Sendable>(_ operation: @MainActor () async -> T) async -> T {
        await $enforcesExternalContinuationLock.withValue(true) { await operation() }
    }

    static func allowsContinuation(_ store: AppStore, scope: AccountTaskScope, enforce: Bool) -> Bool {
        scope.isActive && (!enforce || allows(store))
    }

    /// Capture the originating account scope and task-local policy, but read the lock live.
    static func continuationCheck(for store: AppStore) -> @MainActor @Sendable () -> Bool {
        let scope = store.taskScope, enforce = enforcesExternalContinuationLock
        return { [weak store] in
            guard let store else { return false }
            return allowsContinuation(store, scope: scope, enforce: enforce)
        }
    }

    /// Background paging stays off the main actor. External paging checks every request.
    static func pageCheck(for store: AppStore) -> (@Sendable () async -> Bool)? {
        guard enforcesExternalContinuationLock else { return nil }
        let check = continuationCheck(for: store)
        return { await check() }
    }

    static func coordinator(for store: AppStore, appLock: AppLockCoordinator? = nil) -> AppLockCoordinator {
        appLock ?? store.appEnvironment?.appLockSecurityRegistration?.coordinator
            ?? AppLockSecurityBridge.attachedCoordinator(for: store) ?? .shared
    }

    static func allows(_ store: AppStore, appLock: AppLockCoordinator? = nil) -> Bool {
        !coordinator(for: store, appLock: appLock).refreshForExternalEntry()
    }
}

@MainActor
enum WindowCommandActionDispatcher {
    private static func allows(store: AppStore?, appLock: AppLockCoordinator?) -> Bool {
        if let store { return AppLockActionGate.allows(store, appLock: appLock) }
        return !(appLock ?? .shared).refreshForExternalEntry()
    }

    static func runSync(store: AppStore?, appLock: AppLockCoordinator? = nil, action: @MainActor () -> Void) {
        guard allows(store: store, appLock: appLock) else { return }
        action()
    }

    @discardableResult
    static func runAsync(
        store: AppStore?, appLock: AppLockCoordinator? = nil, action: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        Task { @MainActor in
            guard allows(store: store, appLock: appLock) else { return }
            await AppLockActionGate.withExternalLockGuard(action)
        }
    }
}

/// A menu can stay open with stale enabled items. Check inside the dispatched
/// task, before even activating a window or queuing a route.
@MainActor
public struct MacMenuBarActionController {
    public enum Action: Sendable {
        case interrupt(String, String)
        case create
        case switchWorkspace(String)
        case refresh
    }

    private let store: AppStore
    private let scene: SceneSession?

    public init(store: AppStore, scene: SceneSession? = nil) {
        self.store = store
        self.scene = scene
    }

    public func perform(_ action: Action, openMainWindow: @MainActor () -> Void) async {
        await AppLockActionGate.withExternalLockGuard {
            await execute(action, openMainWindow: openMainWindow)
        }
    }

    private func execute(_ action: Action, openMainWindow: @MainActor () -> Void) async {
        let lock = AppLockActionGate.coordinator(for: store)
        guard !lock.refreshForExternalEntry() else { return }
        switch action {
        case let .interrupt(workspace, session):
            _ = await store.interruptSession(workspaceJid: workspace, sessionId: session)
        case .create:
            openMainWindow()
            guard let jid = scene?.selectedWorkspaceJid ?? store.selectedWorkspaceJid ?? store.workspaces.first?.jid,
                  let created = await store.createSession(in: jid), !lock.refreshForExternalEntry() else { return }
            if let scene {
                await scene.selectSession(workspaceJid: jid, sessionId: created.id, switchToChat: true, loadContent: false)
            } else {
                store.openChatDetail()
            }
        case .switchWorkspace(let jid):
            openMainWindow()
            if let first = store.sessionsByWorkspace[jid]?.first, let environment = store.appEnvironment {
                _ = await environment.routeSystemAction(.session(workspace: jid, id: first.id), send: false, appLock: lock)
            } else if let scene {
                scene.selectedWorkspaceJid = jid
                scene.selectedSessionId = nil
                scene.selectedTab = .chat
            } else {
                store.selectedWorkspaceJid = jid
                store.selectedTab = .chat
            }
        case .refresh:
            await store.refreshWorkspaces()
        }
    }
}
