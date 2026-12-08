import Foundation
import Observation
import SwiftUI
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// Per-window / per-scene state scope (`#140`, RFC-0001 Amendment 2 §4).
///
/// Replaces the legacy `sharedStore.makeWindowStore()` cloning pattern: every open window gets its
/// own lightweight `SceneSession` while sharing a single `AccountSession` (and its one `AppStore`).
@MainActor
@Observable
public final class SceneSession: Identifiable {
    public let id: SceneID
    public let environment: AppEnvironment
    public let isMainWindow: Bool
    public private(set) weak var accountSession: AccountSession?

    public var phase: HCScenePhase = .inactive

    // MARK: - Window-Local Selection & Navigation Projection

    public var selectedWorkspaceJid: String? {
        didSet {
            if oldValue != selectedWorkspaceJid {
                publishVisibleSession()
            }
        }
    }

    public var selectedSessionId: String? {
        didSet {
            if oldValue != selectedSessionId {
                publishVisibleSession()
            }
        }
    }

    public var selectedTab: AppTab = .chat
    public var inspectorPresented = false
    public var chatInboxPresented = false
    public var platformPath: [PlatformDestination] = []
    public var selectedPlatformDestination: PlatformDestination? = .appearance
    public var commandPalettePresented = false
    public var commandPaletteSearchOnly = false
    public var showQuickSwitcher = false
    public var pendingOpenChatDetail = false
    public var openChatDetailTrigger = 0
    public var expandedWorkspaces: Set<String> = []

    @ObservationIgnored private var isDisconnected = false

    public init(
        id: SceneID = SceneID(),
        environment: AppEnvironment,
        accountSession: AccountSession?,
        isMainWindow: Bool = true
    ) {
        self.id = id
        self.environment = environment
        self.accountSession = accountSession
        self.isMainWindow = isMainWindow
    }

    public var activeSessionKey: String? {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return nil }
        return SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
    }

    /// Convenience handle to the shared account store (or signed-out store while signed out).
    public var store: AppStore {
        accountSession?.store ?? environment.activeStore
    }

    /// Reports SwiftUI `scenePhase` from `HappyClawSceneView` into `AppEnvironment` / `SceneRegistry`.
    public func updatePhase(_ newPhase: HCScenePhase) {
        guard !isDisconnected else { return }
        phase = newPhase
        environment.handleScenePhaseChange(scene: self, phase: newPhase)
    }

    /// Unregisters this scene when its SwiftUI window disappears or is discarded.
    public func disconnect() {
        guard !isDisconnected else { return }
        isDisconnected = true
        environment.unregisterSceneSession(self)
    }

    /// Rebinds this window to a replacement `AccountSession` (or `nil` on sign-out) and clears
    /// all window-local selection and transient navigation state so old account state cannot leak.
    public func rebind(to nextSession: AccountSession?) {
        accountSession = nextSession
        selectedWorkspaceJid = nil
        selectedSessionId = nil
        selectedTab = .chat
        inspectorPresented = false
        chatInboxPresented = false
        platformPath = []
        selectedPlatformDestination = .appearance
        commandPalettePresented = false
        commandPaletteSearchOnly = false
        showQuickSwitcher = false
        pendingOpenChatDetail = false
        expandedWorkspaces = []
        if !isDisconnected {
            environment.sceneRegistry.updateVisibleSession(scene: id, sessionKey: nil, isMainWindow: isMainWindow)
        }
    }

    /// Selects a session inside this window without mutating sibling `SceneSession` instances.
    ///
    /// When `loadContent` is `false` (for example, when a push notification tap lands just before
    /// `AppResumeController` triggers a foreground resync), selection updates immediately so
    /// `SceneRegistry.visibleSessionKeys` includes the target session for the single coalesced sync.
    public func selectSession(
        workspaceJid: String,
        sessionId: String,
        switchToChat: Bool = false,
        loadContent: Bool = true,
        mirrorToBackingStore: Bool = false
    ) async {
        selectedWorkspaceJid = workspaceJid
        selectedSessionId = sessionId
        expandedWorkspaces.insert(workspaceJid)
        if switchToChat {
            selectedTab = .chat
            pendingOpenChatDetail = true
            openChatDetailTrigger &+= 1
        }
        guard let session = accountSession, !session.isClosed else { return }
        let targetStore = session.store
        if mirrorToBackingStore {
            if loadContent {
                await targetStore.selectSession(
                    workspaceJid: workspaceJid,
                    sessionId: sessionId,
                    switchToChat: switchToChat
                )
            } else {
                targetStore.selectedWorkspaceJid = workspaceJid
                targetStore.selectedSessionId = sessionId
                targetStore.expandedWorkspaces.insert(workspaceJid)
                if switchToChat {
                    targetStore.openChatDetail()
                }
            }
        } else if loadContent {
            let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
            await targetStore.loadSessionContent(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                key: key
            )
        }
    }

    /// Synchronizes selection state when legacy Stage 1 views update `AppStore`'s selection directly.
    public func syncVisibleSelection(workspaceJid: String?, sessionId: String?) {
        if selectedWorkspaceJid != workspaceJid {
            selectedWorkspaceJid = workspaceJid
        }
        if selectedSessionId != sessionId {
            selectedSessionId = sessionId
        }
        if let workspaceJid {
            expandedWorkspaces.insert(workspaceJid)
        }
    }

    /// Seeds an initial workspace/session for this window if nothing is selected yet.
    public func seedSelectionIfNeeded() async {
        guard let session = accountSession, !session.isClosed else { return }
        let backing = session.store
        guard case .connected = backing.connectionState, selectedWorkspaceJid == nil else { return }
        let jid = backing.selectedWorkspaceJid ?? backing.workspaces.first?.jid
        guard let jid, backing.workspaces.contains(where: { $0.jid == jid }) else { return }
        let sid = (backing.selectedWorkspaceJid == jid ? backing.selectedSessionId : nil)
            ?? backing.sessionsByWorkspace[jid]?.first?.id
        guard let sid else { return }
        await selectSession(
            workspaceJid: jid,
            sessionId: sid,
            switchToChat: backing.pendingOpenChatDetail,
            loadContent: backing.messagesBySessionKey[SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)] == nil,
            mirrorToBackingStore: backing.selectedWorkspaceJid == nil
        )
    }

    public func openChatDetail() {
        selectedTab = .chat
        pendingOpenChatDetail = true
        openChatDetailTrigger &+= 1
    }

    public func openInbox() {
        selectedTab = .chat
        chatInboxPresented = true
    }

    public func openPlatformDestination(_ destination: PlatformDestination) {
        selectedTab = .platform
        selectedPlatformDestination = destination
        platformPath = HCAdaptiveNavigationPolicy.platformPath(
            opening: destination,
            rootShowsSelection: AppStore.platformRootShowsSelection
        )
    }

    /// Routes a system action (push tap, App Intent, deep link) to this window.
    @discardableResult
    public func applySystemRoute(
        _ route: HCSystemRoute,
        send: Bool = false,
        appLock: AppLockCoordinator? = nil,
        skipContentFetch: Bool = false
    ) async -> Bool {
        guard let session = accountSession, !session.isClosed else { return false }
        let backing = session.store
        let handled = await backing.performSystemRoute(
            route,
            send: send,
            appLock: appLock,
            loadSessionContent: !skipContentFetch
        )
        if handled {
            syncVisibleSelection(
                workspaceJid: backing.selectedWorkspaceJid,
                sessionId: backing.selectedSessionId
            )
            selectedTab = backing.selectedTab
            chatInboxPresented = backing.chatInboxPresented
            selectedPlatformDestination = backing.selectedPlatformDestination
            platformPath = backing.platformPath
        }
        return handled
    }

    private func publishVisibleSession() {
        guard !isDisconnected else { return }
        environment.sceneRegistry.updateVisibleSession(
            scene: id,
            sessionKey: activeSessionKey,
            isMainWindow: isMainWindow
        )
    }
}

// MARK: - SwiftUI Environment & Focused Values

private struct HCObservedScenePhaseKey: EnvironmentKey {
    static let defaultValue: HCScenePhase = .active
}

public extension EnvironmentValues {
    /// Current window's scene phase propagated from the single `@Environment(\.scenePhase)`
    /// observer in `Apps/Shared/HappyClawSceneView.swift`.
    var hcScenePhase: HCScenePhase {
        get { self[HCObservedScenePhaseKey.self] }
        set { self[HCObservedScenePhaseKey.self] = newValue }
    }
}

private struct HappyClawSceneSessionFocusedKey: FocusedValueKey {
    typealias Value = SceneSession
}

public extension FocusedValues {
    var happyClawSceneSession: SceneSession? {
        get { self[HappyClawSceneSessionFocusedKey.self] }
        set { self[HappyClawSceneSessionFocusedKey.self] = newValue }
    }
}
