import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit

@MainActor
enum AppLockActionGate {
    static func coordinator(for store: AppStore, appLock: AppLockCoordinator? = nil) -> AppLockCoordinator {
        appLock ?? store.appEnvironment?.appLockSecurityRegistration?.coordinator
            ?? AppLockSecurityBridge.attachedCoordinator(for: store) ?? .shared
    }

    static func allows(_ store: AppStore, appLock: AppLockCoordinator? = nil) -> Bool {
        !coordinator(for: store, appLock: appLock).refreshForExternalEntry()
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
