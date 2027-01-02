import Foundation
import HappyClawChatUI
import Observation
import SwiftUI
import HappyClawCore
import HappyClawKit
import HappyClawSession
import HappyClawFeatureSupport

/// Push destination inside the regular-width chat detail `NavigationStack` so secondary details
/// (e.g. Work Item details opened from Chat) push cleanly instead of popping a small modal sheet.
public enum HCRegularChatDetailRoute: Hashable, Sendable {
    case workItem(id: String)
}

/// Push destination inside `AutomationsFeatureView`'s `NavigationStack` so resizing across
/// compact and regular widths keeps the active Automation or Work Item detail intact.
public enum HCAutomationDetailRoute: Hashable, Sendable {
    case automation(id: String)
    case workItem(id: String)
}

/// Presentation payload for the per-session unified Background Tasks & Log Tail Sheet.
public struct BackgroundTasksSheetRequest: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let workspaceJid: String
    public let sessionId: String
    public let focusTaskId: String?

    public init(
        id: UUID = UUID(),
        workspaceJid: String,
        sessionId: String,
        focusTaskId: String? = nil
    ) {
        self.id = id
        self.workspaceJid = workspaceJid
        self.sessionId = sessionId
        self.focusTaskId = focusTaskId
    }
}

/// Per-window / per-scene state scope (`#140`, RFC-0001 Amendment 2 §4).
///
/// Replaces the legacy `sharedStore.makeWindowStore()` cloning pattern: every open window gets its
/// own lightweight `SceneSession` owning window-local selection, composer draft, attachments,
/// quoted reply, inspector, navigation, and scroll triggers while sharing a single `AccountSession`
/// (and its one `AppStore`) across all windows.
@MainActor
@Observable
public final class SceneSession: Identifiable {
    public let id: SceneID
    @ObservationIgnored let instanceID = UUID()
    public let environment: AppEnvironment
    public let isMainWindow: Bool
    public private(set) weak var accountSession: AccountSession?

    public var phase: HCScenePhase = .inactive

    // MARK: - Window-Local Selection & Navigation State

    /// Per-window speech-to-text dictation controller so switching sessions or dictating in one
    /// window never cancels or collides with a sibling window sharing the same `AccountSession`.
    let voiceDictation = ComposerVoiceDictation()
    /// Fallback Stop ↔ Send guard used only before an `AccountSession` is bound; once bound,
    /// all windows share `accountSession.stopSendGuard` so 10 s stop-patience recovery survives
    /// closing the initiating window.
    @ObservationIgnored private let fallbackStopSendGuard = HCStopSendGuardController()
    public var stopSendGuard: HCStopSendGuardController {
        accountSession?.stopSendGuard ?? fallbackStopSendGuard
    }
    /// Test-injectable safe-mode override (defaults to `environment.launchGuard.isSafeMode`).
    @ObservationIgnored public var launchSafeModeOverride: Bool?
    @ObservationIgnored var isApplyingSelectionBatch = false

    public var selectedWorkspaceJid: String? {
        didSet {
            if oldValue != selectedWorkspaceJid {
                voiceDictation.cancel()
                publishVisibleSession()
            }
        }
    }

    public var selectedSessionId: String? {
        didSet {
            if oldValue != selectedSessionId {
                voiceDictation.cancel()
                publishVisibleSession()
            }
        }
    }

    @ObservationIgnored private var isReconcilingRegularSettingsTab = false

    public var selectedTab: AppTab = .chat {
        didSet {
            let previousSection = HCShellChromePolicy.section(for: oldValue)
            let nextSection = HCShellChromePolicy.section(for: selectedTab)
            if previousSection != nextSection, nextSection != .chat {
                voiceDictation.cancel()
            }
            if !isReconcilingRegularSettingsTab, nextSection != .platform, settingsSheetPresented {
                settingsSheetPresented = false
            }
            if previousSection != nextSection, nextSection == .chat,
               !isReconcilingRegularSettingsTab, !settingsSheetPresented,
               !isCompactConversationListRoot, !isDisconnected, let key = activeSessionKey {
                acknowledgeSessionViewed(key: key)
            }
        }
    }
    public var inspectorPresented = false
    public var chatInboxPresented = false
    /// Native large Settings Sheet presented over the regular-width unified split shell so opening
    /// Settings never unmounts the active chat transcript, scroll position, or composer draft.
    public var settingsSheetPresented = false {
        didSet {
            if settingsSheetPresented && !oldValue {
                voiceDictation.cancel()
            }
        }
    }
    /// Bound to the unified sidebar's `.searchable(isPresented:)` so collapsed rail Search can
    /// expand the sidebar and focus search directly without layout jumps on first keystroke.
    public var sidebarSearchPresented = false
    /// Window-scoped sidebar & in-chat search transient UI state (rename drafts, modals, search bar)
    /// owned by `SceneSession` so global `Esc` / `⌘F` commands and Book Posture swaps share one source of truth.
    let sidebarTransientState = HCSidebarTransientState()
    /// Window-scoped chat row UI state (expanded code blocks, traces, `<details>`, horizontal code
    /// scroll offsets) owned by `SceneSession` so Compact⇄Regular and Book Posture transitions keep
    /// disclosures open without collapsing or jumping scroll; reset on `rebind(to:)` (FLP-495).
    public private(set) var rowUIState = ChatRowUIStateStore()
    /// True while composer-owned modals (`ModelPickerSheet`, `ComposerPageEditor`, photo/file/camera pickers) are up.
    public var composerModalPresented = false
    /// True while sidebar-owned modals (`SessionsListModalsHost` sheets, alerts, or confirmation dialogs) are up.
    public var sidebarModalPresented = false
    /// True while message-row modal actions (lightbox, file preview, QuickLook, confirmation dialog) are up.
    public var rowActionModalPresented = false
    /// True while `UnifiedRegularSplitShell` is mounted and injecting `sidebarTransientState` into `ChatFeatureView`.
    /// Compact and macOS shells keep local chat sheets and leave this `false` so `⌘F` falls back cleanly to global search.
    var hostsSharedInChatSearch = false
    /// Window-scoped one-shot request to focus this scene's composer (used by `⌘L` and `⌘[`/`⌘]`),
    /// consumed on mount/change without affecting sibling windows sharing the same `AppStore`.
    public var pendingComposerFocusRequest = false
    /// Weak reference to this scene's host `UIWindow`/`NSWindow` so multi-window modal probes stay window-scoped.
    @ObservationIgnored weak var hostWindow: AnyObject?
    /// Work-item ID presented as a detail sheet (e.g. APNs approval fallback or deep link).
    public var presentedWorkItemDetailID: String?
    /// Secondary detail stack pushed inside regular-width Chat detail (e.g. Work Item details).
    public var chatDetailPath: [HCRegularChatDetailRoute] = []
    public var platformPath: [PlatformDestination] = []
    public var platformDetailPath: [PlatformDestination] = []
    public var selectedPlatformDestination: PlatformDestination? = .appearance
    public var commandPalettePresented = false
    public var commandPaletteSearchOnly = false
    public var showQuickSwitcher = false
    public var pendingOpenChatDetail = false
    /// True while a compact shell is parked on the conversation list root (no `.session` detail pushed).
    /// Suppresses visible-session registration so completions of the restored default session still
    /// record unread markers until the user actually opens the conversation (FLP-533).
    public var isCompactConversationListRoot = false {
        didSet {
            guard isCompactConversationListRoot != oldValue else { return }
            publishVisibleSession()
            if !isCompactConversationListRoot,
               !isDisconnected,
               HCShellChromePolicy.section(for: selectedTab) == .chat,
               let key = activeSessionKey {
                acknowledgeSessionViewed(key: key)
            }
        }
    }
    public var openChatDetailTrigger = 0
    public var scrollToBottomTrigger = 0
    public var contentPlacementTrigger = 0
    public var showWorkspaceFilesSheet = false
    public var backgroundTasksSheet: BackgroundTasksSheetRequest?
    /// A web link from the chat shown in the in-app browser.
    var presentedWebPage: HCWebPage?
    public var pendingFilesBrowserSubpath = ""
    public var contextResetTarget: String?
    public var showCreateWorkspace = false
    public var newSessionWorkspaceJid: String?
    public var profileBindingWorkspaceJid: String?
    public var imBindingTarget: HCImBindingTarget?
    public var expandedWorkspaces: Set<String> = []
    /// Selections and navigation stacks inside the 智能体 / 自动化 sections so switching sections
    /// or resizing between compact and regular widths never pops back to the root list.
    public var agentsSelectedProfileId: String?
    public var agentsCompactPath: [String] = []
    public var automationsPath: [HCAutomationDetailRoute] = []
    public var automationsSegment = 0
    public var automationsWorkItemFilter: WorkItemFilter = .all
    public var automationsWorkspaceJid: String?
    /// The conversation list's 按工作区分组 toggle (directory mode).
    public var conversationListGroupedByWorkspace = false
    /// The conversation list's feed (scope, status filter, search, loaded screens, expanded
    /// groups). The section shell remounts the list on every section switch; reusing the model
    /// keeps all of that. Not observed: only the list reads it, once when it is built.
    @ObservationIgnored var conversationFeedModel: SessionFeedModel?
    /// Whether the chat split view shows its sidebar; a collapsed sidebar stays collapsed after a
    /// trip through another section.
    public var chatSplitVisibility: NavigationSplitViewVisibility = .automatic
    /// Explicit seed flag because SwiftUI's `NavigationSplitViewVisibility.automatic` compares
    /// equal to `.detailOnly` on iOS and cannot distinguish an unseeded scene from a hidden sidebar.
    /// Observed so `UnifiedRegularSplitShell` refreshes `showsCollapsedRail` on first seed.
    var hasConfiguredChatSplitVisibility = false

    // MARK: - Window-Local Composer & Loading State

    /// Quantized O(1) boundary state derived from `composerText`.
    /// Mutated only when a boundary flips (`isEmpty` / `hasSlashPrefix` / `hasMentionTrigger` / `offersPageEditor`)
    /// so outer composer views never redraw per keystroke during ordinary typing.
    public private(set) var composerDraftBoundaries: HCComposerDraftBoundaries = .empty

    public var composerText: String = "" {
        didSet {
            let nextBoundaries = HCComposerDraftBoundaries.evaluate(composerText)
            if composerDraftBoundaries != nextBoundaries {
                composerDraftBoundaries = nextBoundaries
            }
            guard !isSwitchingSessionDraft, !store.isApplyingCloudSnapshot, let key = activeSessionKey else { return }
            if nextBoundaries.isEmpty {
                store.deleteDraft(for: key)
            } else {
                let scoped = store.draftKey(key)
                let ts = HCDraftPersistencePolicy.nextMonotonicTimestamp(
                    now: environment.now().timeIntervalSince1970,
                    existingUpdatedAt: store.draftsBySessionKey[scoped]?.updatedAt,
                    deletionTimestamp: store.draftDeletions[scoped]
                )
                store.draftsBySessionKey[scoped] = SyncedDraft(text: composerText, updatedAt: ts)
            }
            store.scheduleDebouncedDraftPersistence()
        }
    }

    public var composerAttachments: [OutgoingImageAttachment] = [] {
        didSet {
            if !isSwitchingSessionDraft, let key = activeSessionKey {
                attachmentsBySessionKey[key] = composerAttachments
            }
        }
    }

    public var composerFollowUpMode: FollowUpMode = .queue
    public var isSwitchingSessionDraft = false
    /// Window-local synchronous submission guard covering `triggerSendDraft`, auto-session creation,
    /// and outbox staging before `sendingSessionKeys` takes over per session.
    var submittingDraftToken: UUID?
    var isSubmittingDraft: Bool { submittingDraftToken != nil }

    func beginDraftSubmission() -> UUID? {
        guard !isSending else { return nil }
        let token = UUID()
        submittingDraftToken = token
        return token
    }

    func endDraftSubmission(_ token: UUID) {
        if submittingDraftToken == token {
            submittingDraftToken = nil
        }
    }
    public var isLoadingOlderMessages = false
    public var isLoadingFiles = false

    var attachmentsBySessionKey: [String: [OutgoingImageAttachment]] = [:]

    /// Large pastes shown as chips above the composer, per session (or unkeyed before a session exists), in memory only.
    var pastedBlocksBySessionKey: [String: [HCPastedTextBlock]] = [:]
    var unkeyedPastedBlocks: [HCPastedTextBlock] = []

    public var composerPastedBlocks: [HCPastedTextBlock] {
        get {
            if let key = activeSessionKey { return pastedBlocksBySessionKey[key] ?? [] }
            return unkeyedPastedBlocks
        }
        set {
            if let key = activeSessionKey {
                pastedBlocksBySessionKey[key] = newValue.isEmpty ? nil : newValue
            } else {
                unkeyedPastedBlocks = newValue
            }
        }
    }
    var replyingToMessageBySessionKey: [String: ChatMessage] = [:]

    public var replyingToMessage: ChatMessage? {
        get {
            guard let key = activeSessionKey else { return nil }
            return replyingToMessageBySessionKey[key]
        }
        set {
            guard let key = activeSessionKey else { return }
            if let newValue {
                replyingToMessageBySessionKey[key] = newValue
            } else {
                replyingToMessageBySessionKey.removeValue(forKey: key)
            }
        }
    }

    @ObservationIgnored var fileBrowseRequest = UUID()
    @ObservationIgnored var hasProvisionalCacheSeed = false
    @ObservationIgnored var lastSubmittedClientMessageId: String?
    @ObservationIgnored private let activeMessagesMemo = ActiveMessagesMemo()
    @ObservationIgnored private(set) var isDisconnected = false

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

    // MARK: - Derived Projections (Window Selection × Shared AccountStore)

    /// Stable per-window scope key for `HCInteractionTiming` so concurrent windows never collide.
    public var timingScope: String { id.rawValue.uuidString }

    public var activeSessionKey: String? {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return nil }
        return SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
    }

    /// Convenience handle to the shared account store (or signed-out store while signed out).
    public var store: AppStore {
        accountSession?.store ?? environment.activeStore
    }

    public var selectedWorkspace: WorkspaceGroup? {
        store.workspaces.first { $0.jid == selectedWorkspaceJid }
    }

    public var selectedSession: SessionInfo? {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return nil }
        return store.sessionsByWorkspace[wsJid]?.first { $0.id == sid }
    }

    public var activeMessages: [ChatMessage] {
        guard let key = activeSessionKey else { return [] }
        let backing = store
        // currentUser is read only when there is pending outbox work, so a profile refresh
        // doesn't invalidate chat views that have none.
        return activeMessagesMemo.timeline(
            sessionKey: key, messages: backing.messagesBySessionKey[key] ?? [],
            pendingOutgoing: backing.pendingOutgoing, followUps: backing.followUpsBySessionKey[key] ?? [],
            sender: backing.currentUser?.id ?? "me", senderName: backing.currentUser?.displayName ?? "我")
    }

    public var activeHasMoreMessages: Bool {
        guard let key = activeSessionKey else { return false }
        return store.hasMoreMessagesBySessionKey[key] ?? false
    }

    public var activeReducer: StreamTurnReducer {
        guard let key = activeSessionKey else { return StreamTurnReducer() }
        return store.sharedData.liveTurnCell(for: key).reducer
    }

    var activeLiveTurnState: ChatLiveTurnState {
        guard let key = activeSessionKey else { return ChatLiveTurnState() }
        return store.sharedData.liveTurnCell(for: key).turnState
    }

    var activeLiveTurnDelta: ChatLiveTurnDelta {
        guard let key = activeSessionKey else { return ChatLiveTurnDelta(reducer: StreamTurnReducer()) }
        return store.sharedData.liveTurnCell(for: key).scrollDelta
    }

    var activeLiveRunStatus: ChatLiveRunStatusState {
        guard let key = activeSessionKey else { return ChatLiveRunStatusState() }
        return store.sharedData.liveTurnCell(for: key).statusState
    }

    var activeWorkflowRuns: [WorkflowRunSnapshot] {
        guard let key = activeSessionKey else { return [] }
        return store.sharedData.liveTurnCell(for: key).workflowRuns
    }

    var activeWorkflowExclusionIds: Set<String> {
        guard let key = activeSessionKey else { return [] }
        return store.sharedData.liveTurnCell(for: key).workflowExclusionIds
    }

    var activeWorkflowLastActivityByTaskId: [String: TimeInterval] {
        guard let key = activeSessionKey else { return [:] }
        return store.sharedData.liveTurnCell(for: key).workflowLastActivityByTaskId
    }

    public var activeFollowUps: [QueuedFollowUp] {
        guard let key = activeSessionKey else { return [] }
        return store.followUpsBySessionKey[key] ?? []
    }

    public var activeContextUsage: ContextUsage? {
        guard let key = activeSessionKey else { return nil }
        return store.contextUsageBySessionKey[key]
    }

    public var activeModelSelection: SessionModelSelectionState? {
        guard let key = activeSessionKey else { return nil }
        return store.modelSelectionBySessionKey[key]
    }

    public var activeModelSummary: SessionModelSummary {
        let fallback = SessionModelSummary(connectionName: "默认连接", model: "默认模型", effort: nil)
        guard let key = activeSessionKey else { return fallback }
        return store.modelSummaryBySessionKey[key] ?? fallback
    }

    public var activeModelOptions: [ModelOptionItem] {
        let backing = store
        guard let wsJid = selectedWorkspaceJid else {
            return backing.modelOptionsByWorkspace.values.first(where: { !$0.isEmpty }) ?? []
        }
        let list = backing.modelOptionsByWorkspace[wsJid] ?? []
        if !list.isEmpty { return list }
        return backing.modelOptionsByWorkspace.values.first(where: { !$0.isEmpty }) ?? []
    }

    public var activeFiles: [WorkspaceFileEntry] {
        guard let wsJid = selectedWorkspaceJid else { return [] }
        return store.filesByWorkspace[wsJid] ?? []
    }

    public var activeAutocompleteFiles: [WorkspaceFileEntry] {
        guard let key = activeSessionKey else { return [] }
        return store.sharedData.autocompleteRootFilesBySessionKey[key] ?? []
    }

    public var isLoadingActiveAutocompleteFiles: Bool {
        guard let key = activeSessionKey else { return false }
        return store.sharedData.loadingAutocompleteFileKeys.contains(key)
    }

    public var activeTodos: [TodoItem] {
        let liveTodos = activeSessionKey.map { store.sharedData.liveTurnCell(for: $0).todos } ?? []
        if !liveTodos.isEmpty { return liveTodos }
        return TodoItem.fromTrailingAssistantMessages(activeMessages)
    }

    public var activeSessionDelegations: [WorkItem] {
        guard let accountSession, !accountSession.isClosed, let ws = selectedWorkspace,
              ws.workMode == "multi", accountSession.store.currentUser?.role != "guest",
              let sessionId = selectedSessionId else { return [] }
        let items = accountSession.workItemsStore.itemsByWorkspace[ws.jid] ?? []
        let personWroteAt = HCMultiTaskDelegationPolicy.lastPersonMessageAt(in: activeMessages)
        return HCMultiTaskDelegationPolicy.sessionDelegations(
            items: items,
            sessionId: sessionId,
            personWroteAt: personWroteAt
        )
    }

    public var activeBackgroundTasksCell: SessionBackgroundTasksCell? {
        guard let accountSession, !accountSession.isClosed, let key = activeSessionKey else { return nil }
        return accountSession.backgroundTasksStore.cell(for: key)
    }

    public func openBackgroundTasksSheet(focusTaskId: String? = nil) {
        guard let workspaceJid = selectedWorkspaceJid, let sessionId = selectedSessionId else { return }
        backgroundTasksSheet = BackgroundTasksSheetRequest(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            focusTaskId: focusTaskId
        )
    }

    public var isActiveSessionRunning: Bool {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return false }
        return store.isSessionRunning(workspaceJid: wsJid, sessionId: sid)
    }

    public var isActiveSessionStopping: Bool {
        guard let key = activeSessionKey else { return false }
        return store.stoppingSessionKeys.contains(key)
    }

    public var isSending: Bool {
        isSubmittingDraft || (activeSessionKey.map { store.sendingSessionKeys.contains($0) || store.stagingSessionKeys.contains($0) } ?? false)
    }

    public var canInterruptActiveWorkspaceRun: Bool {
        guard let workspace = selectedWorkspace else { return false }
        if workspace.readOnly == true { return false }
        if let canModify = workspace.canModify { return canModify }
        return true
    }

    // MARK: - Scene Lifecycle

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
        voiceDictation.cancel()
        // Never reset `accountSession?.stopSendGuard` on window close: sibling windows must
        // inherit any in-flight stop deadline for 10s patience recovery.
        fallbackStopSendGuard.reset()
        HCInteractionTiming.removeScope(timingScope)
        environment.unregisterSceneSession(self)
    }

    /// Rebinds this window to a replacement `AccountSession` (or `nil` on sign-out) and clears
    /// all window-local selection, composer, attachments, and transient navigation state synchronously
    /// so old account state cannot leak across windows.
    public func rebind(to nextSession: AccountSession?) {
        voiceDictation.cancel()
        fallbackStopSendGuard.reset()
        HCInteractionTiming.cancelAll(inScope: timingScope)
        accountSession = nextSession
        isSwitchingSessionDraft = true
        selectedWorkspaceJid = nil
        selectedSessionId = nil
        composerText = ""
        composerAttachments = []
        attachmentsBySessionKey = [:]
        pastedBlocksBySessionKey = [:]
        unkeyedPastedBlocks = []
        replyingToMessageBySessionKey = [:]
        isSwitchingSessionDraft = false
        submittingDraftToken = nil
        composerFollowUpMode = .queue
        selectedTab = .chat
        inspectorPresented = false
        chatInboxPresented = false
        settingsSheetPresented = false
        sidebarSearchPresented = false
        sidebarTransientState.reset()
        rowUIState.pruneScopes(keeping: [])
        rowUIState = ChatRowUIStateStore()
        composerModalPresented = false
        sidebarModalPresented = false
        rowActionModalPresented = false
        pendingComposerFocusRequest = false
        presentedWebPage = nil
        backgroundTasksSheet = nil
        presentedWorkItemDetailID = nil
        chatDetailPath = []
        platformPath = []
        platformDetailPath = []
        selectedPlatformDestination = .appearance
        agentsSelectedProfileId = nil
        agentsCompactPath = []
        automationsPath = []
        automationsSegment = 0
        automationsWorkItemFilter = .all
        automationsWorkspaceJid = nil
        conversationListGroupedByWorkspace = false
        conversationFeedModel?.invalidate()
        conversationFeedModel = nil
        chatSplitVisibility = .automatic
        hasConfiguredChatSplitVisibility = false
        commandPalettePresented = false
        commandPaletteSearchOnly = false
        showQuickSwitcher = false
        pendingOpenChatDetail = false
        isCompactConversationListRoot = false
        showWorkspaceFilesSheet = false
        pendingFilesBrowserSubpath = ""
        contextResetTarget = nil
        showCreateWorkspace = false
        newSessionWorkspaceJid = nil
        profileBindingWorkspaceJid = nil
        imBindingTarget = nil
        expandedWorkspaces = []
        isLoadingOlderMessages = false
        isLoadingFiles = false
        fileBrowseRequest = UUID()
        hasProvisionalCacheSeed = false
        lastSubmittedClientMessageId = nil
        if !isDisconnected {
            environment.sceneRegistry.updateVisibleSession(scene: id, sessionKey: nil, isMainWindow: isMainWindow)
        }
    }

    public func dismissTransientOverlaysForAppLock() {
        voiceDictation.cancel()
        HCInteractionTiming.cancelAll(inScope: timingScope)
        showQuickSwitcher = false
        commandPalettePresented = false
        showCreateWorkspace = false
        newSessionWorkspaceJid = nil
        profileBindingWorkspaceJid = nil
        imBindingTarget = nil
        contextResetTarget = nil
        inspectorPresented = false
        chatInboxPresented = false
        settingsSheetPresented = false
        sidebarSearchPresented = false
        sidebarTransientState.inChatSearchVisible = false
        presentedWorkItemDetailID = nil
        showWorkspaceFilesSheet = false
        backgroundTasksSheet = nil
    }

    public func pushRegularChatWorkItemDetail(id: String) {
        let route = HCRegularChatDetailRoute.workItem(id: id)
        if chatDetailPath.last != route {
            chatDetailPath.append(route)
        }
    }

    public func requestScrollToBottom() {
        scrollToBottomTrigger &+= 1
    }

    public func requestContentPlacement() {
        contentPlacementTrigger &+= 1
    }

    public func openChatDetail() {
        selectedTab = .chat
        if settingsSheetPresented {
            settingsSheetPresented = false
        }
        if chatInboxPresented {
            chatInboxPresented = false
        }
        pendingOpenChatDetail = true
        openChatDetailTrigger &+= 1
    }

    public func openInbox() {
        if settingsSheetPresented {
            settingsSheetPresented = false
        }
        selectedTab = .chat
        chatInboxPresented = true
    }

    /// Restores the underlying detail tab after presenting the regular-width Settings Sheet so
    /// `selectedTab.didSet` treats the assignment as an internal redirect rather than an explicit
    /// section navigation request that should dismiss the sheet.
    func applyRegularSettingsTabRedirect(_ tab: AppTab) {
        isReconcilingRegularSettingsTab = true
        defer { isReconcilingRegularSettingsTab = false }
        selectedTab = tab
    }

    public func openPlatformDestination(_ destination: PlatformDestination) {
        selectedTab = .platform
        selectedPlatformDestination = destination
        platformDetailPath = []
        platformPath = HCAdaptiveNavigationPolicy.platformPath(
            opening: destination,
            rootShowsSelection: AppStore.platformRootShowsSelection
        )
    }

    public func requestOpenQuickSwitcher(isAppLocked: Bool = AppLockCoordinator.shared.isLocked) {
        guard !isAppLocked else {
            showQuickSwitcher = false
            return
        }
        if settingsSheetPresented {
            settingsSheetPresented = false
        }
        selectedTab = .chat
        showQuickSwitcher = true
    }

    public func isWorkspaceExpanded(_ workspaceJid: String) -> Bool {
        expandedWorkspaces.contains(workspaceJid)
    }

    public func toggleWorkspaceExpanded(_ workspaceJid: String) {
        if expandedWorkspaces.contains(workspaceJid) {
            expandedWorkspaces.remove(workspaceJid)
        } else {
            expandedWorkspaces.insert(workspaceJid)
            let backing = store
            if backing.sessionsByWorkspace[workspaceJid]?.isEmpty ?? true {
                let scope = backing.taskScope
                backing.taskScope.spawn { [weak backing] in
                    guard let backing, scope.isActive else { return }
                    await backing.refreshSessions(workspaceJid: workspaceJid)
                }
            }
        }
        if store.persistsSessionState {
            // Persisted as account-scoped "most recently active window" (last-writer-wins) state
            // so cold relaunches and newly opened windows inherit the latest sidebar expansion.
            store.userDefaults.set(
                Array(expandedWorkspaces),
                forKey: store.scopedDefaultsKey(AppStore.expandedWorkspacesDefaultsKey)
            )
        }
    }

    static func resolveInitialCacheSeedSelection(
        workspaces: [WorkspaceGroup],
        sessionsByWorkspace: [String: [SessionInfo]],
        savedWorkspaceJid: String?,
        savedSessionId: String?,
        persistsSessionState: Bool
    ) -> (workspaceJid: String, sessionId: String?)? {
        guard !workspaces.isEmpty else { return nil }
        let decision = resolveSeedSelection(
            .cacheHydration(
                workspaces: workspaces,
                sessionsByWorkspace: sessionsByWorkspace,
                savedWorkspaceJid: savedWorkspaceJid,
                savedSessionId: savedSessionId,
                persistsSessionState: persistsSessionState
            )
        )
        switch decision {
        case .noOp:
            return nil
        case let .seedEmptyWorkspace(workspaceJid, _, _):
            return (workspaceJid, nil)
        case let .finalizeMatchingProvisionalSeed(workspaceJid, sessionId, _, _, _),
             let .selectSession(workspaceJid, sessionId, _, _, _, _, _):
            return (workspaceJid, sessionId)
        }
    }
}

extension SceneSession.SeedSelectionInputs {
    /// Named preset for `AppStore.hydrateFromDiskCache()` cold-start SWR directory seeding before
    /// live `/api/auth/me` and `/api/groups` reconciliation completes.
    nonisolated static func cacheHydration(
        workspaces: [WorkspaceGroup],
        sessionsByWorkspace: [String: [SessionInfo]],
        savedWorkspaceJid: String?,
        savedSessionId: String?,
        persistsSessionState: Bool
    ) -> Self {
        var sessionIdsByWorkspace: [String: [String]] = [:]
        for ws in Set([savedWorkspaceJid, workspaces.first?.jid].compactMap { $0 }) {
            if let ids = sessionsByWorkspace[ws]?.map(\.id), !ids.isEmpty {
                sessionIdsByWorkspace[ws] = ids
            }
        }
        return Self(
            isConnected: true,
            workspaceJids: workspaces.map(\.jid),
            sessionIdsByWorkspace: sessionIdsByWorkspace,
            hasBlockingPendingSystemRoute: false,
            needsLiveBootstrapAfterCacheHydration: true,
            hasAuthenticatedUser: false,
            isLoadingSessions: false,
            hasPendingLiveBootstrapTask: true,
            storeSelectedWorkspaceJid: nil,
            storeSelectedSessionId: nil,
            pendingOpenChatDetail: false,
            populatedMessageSessionKeys: [],
            nonEmptyPlaceholderSessionKeys: [],
            persistsSessionState: persistsSessionState,
            savedWorkspaceJid: savedWorkspaceJid,
            savedSessionId: savedSessionId,
            sceneSelectedWorkspaceJid: nil,
            sceneSelectedSessionId: nil,
            sceneExpandedWorkspaces: [],
            hasProvisionalCacheSeed: false,
            hasActiveNewSessionSheet: false,
            hasComposerDraftText: false,
            hasComposerAttachments: false,
            selectedTab: .chat,
            chatInboxPresented: false
        )
    }
}

// MARK: - SwiftUI Environment & Focused Values

extension FocusedValues {
    @Entry public var happyClawSceneSession: SceneSession?
}
