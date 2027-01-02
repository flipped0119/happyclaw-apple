import SwiftUI
import HappyClawChatUI
#if canImport(UIKit)
import UIKit
#endif
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
import HappyClawFeatureSupport

/// Isolates `ChatFeatureView`'s scene-driven sheets into shallow sibling `.background` leaf drivers
/// (matching `SessionsListModalsHost`), preventing Debug builds from wrapping the entire chat
/// hierarchy in four chained `.sheet` modifiers.
struct ChatShellSheetsHost: View {
    let store: AppStore
    let scene: SceneSession

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background {
                ChatShellWebAndFilesSheetsDriver(scene: scene)
            }
            .background {
                ChatShellTasksAndSwitcherSheetsDriver(store: store, scene: scene)
            }
    }
}

private struct ChatShellWebAndFilesSheetsDriver: View {
    let scene: SceneSession

    var body: some View {
        @Bindable var bindableScene = scene
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            #if canImport(UIKit) && canImport(SafariServices)
            .sheet(item: $bindableScene.presentedWebPage) { page in
                HCSafariView(url: page.url).ignoresSafeArea(edges: .bottom)
            }
            #endif
            .sheet(item: Binding<WorkspaceGroup?>(
                get: { scene.showWorkspaceFilesSheet ? scene.selectedWorkspace : nil },
                set: {
                    if $0 == nil {
                        scene.showWorkspaceFilesSheet = false
                        scene.pendingFilesBrowserSubpath = ""
                    }
                }
            )) { ws in
                WorkspaceFilesBrowserSheet(
                    workspace: ws,
                    sessionId: scene.selectedSessionId,
                    initialSubpath: scene.pendingFilesBrowserSubpath
                )
            }
    }
}

private struct ChatShellTasksAndSwitcherSheetsDriver: View {
    let store: AppStore
    let scene: SceneSession

    var body: some View {
        @Bindable var bindableScene = scene
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .sheet(item: $bindableScene.backgroundTasksSheet) { request in
                BackgroundTasksSheetView(request: request)
                    .hcMediumOrLargeSheetDetents()
                    .presentationDragIndicator(.visible)
                    .hcAdaptiveSheetFrame(minWidth: 520, idealWidth: 620, minHeight: 460, idealHeight: 640)
            }
            .sheet(isPresented: $bindableScene.showQuickSwitcher, onDismiss: {
                if let jid = store.deferredSessionCreationWorkspaceJid {
                    store.deferredSessionCreationWorkspaceJid = nil
                    scene.newSessionWorkspaceJid = jid
                }
            }) {
                QuickWorkspaceSwitcherSheet()
                    .hcMediumOrLargeSheetDetents()
                    .presentationDragIndicator(.visible)
                    .hcAdaptiveSheetFrame(minWidth: 460, idealWidth: 520, minHeight: 440, idealHeight: 560)
            }
    }
}

/// Per-session loading projection cached on `ChatFeatureView`.
///
/// While `sessionKey == activeSessionKey`, `resolve` returns `isLoading` without reading
/// `store.loadingMessageKeys`, keeping `ChatFeatureView.body` completely unsubscribed from
/// background session loads. On the very first render or synchronous session switch before the
/// sibling observer syncs (`sessionKey != activeSessionKey`), `resolve` falls back once so the
/// initial scroll surface identity and opening phase never bounce `.content -> .loading -> .content`.
struct ChatSessionLoadingProjection: Equatable, Sendable {
    var sessionKey: String?
    var isLoading: Bool

    init(sessionKey: String? = nil, isLoading: Bool = false) {
        self.sessionKey = sessionKey
        self.isLoading = isLoading
    }

    static func resolve(
        projected: ChatSessionLoadingProjection,
        activeSessionKey: String?,
        fallback: (String) -> Bool
    ) -> Bool {
        guard let activeSessionKey else { return false }
        if projected.sessionKey == activeSessionKey {
            return projected.isLoading
        }
        return fallback(activeSessionKey)
    }
}

/// Invisible sibling observer projecting only the active session's loading boolean out of
/// `store.loadingMessageKeys` so background session loads never invalidate `ChatFeatureView.body`.
struct ChatSessionLoadingObserver: View {
    let store: AppStore
    let scene: SceneSession
    @Binding var projection: ChatSessionLoadingProjection

    static func isActiveSessionLoading(
        activeSessionKey: String?,
        loadingMessageKeys: Set<String>
    ) -> Bool {
        guard let key = activeSessionKey else { return false }
        return loadingMessageKeys.contains(key)
    }

    var body: some View {
        let activeKey = scene.activeSessionKey
        let next = ChatSessionLoadingProjection(
            sessionKey: activeKey,
            isLoading: Self.isActiveSessionLoading(
                activeSessionKey: activeKey,
                loadingMessageKeys: store.loadingMessageKeys
            )
        )
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: next, initial: true) { _, value in
                if projection != value { projection = value }
            }
    }
}

/// Isolates `ChatFeatureView`'s page-level side effects, session observers, loading projection,
/// fresh-row tracking, work-item refresh trigger, and iOS keyboard/window observation into shallow
/// sibling `.background` leaf drivers so `ChatFeatureView.body` stays shallow and unsubscribed from
/// unrelated global collections.
struct ChatPageObserversHost: View {
    let store: AppStore
    let scene: SceneSession
    let scroll: ChatScrollController
    let compactFloating: HCCompactFloatingController
    let reduceMotion: Bool
    let isKeyboardActive: Bool
    let compactFloatingInputs: () -> CompactFloatingChromeInputs
    #if canImport(UIKit)
    let windowBox: ChatFeatureView.WeakWindowBox
    @Binding var isSoftwareKeyboardCoveringComposer: Bool
    #endif
    @Binding var liveTurn: ChatLiveTurnState
    @Binding var loadingProjection: ChatSessionLoadingProjection
    @Binding var isComposerFocused: Bool
    @Binding var freshRows: ChatFreshRows
    @Binding var renderWindow: ChatRenderWindow
    let onOlderPagingDragRetry: () -> Void
    let onSessionKeyChanged: (_ oldKey: String?) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background {
                ChatLiveTurnObserver(state: $liveTurn) {
                    scroll.handle(.streamDeltaArrived)
                }
            }
            .background {
                ChatSessionLoadingObserver(
                    store: store,
                    scene: scene,
                    projection: $loadingProjection
                )
            }
            .background {
                ChatFreshRowsAndWorkItemsObserver(
                    scene: scene,
                    freshRows: $freshRows,
                    renderWindow: $renderWindow
                )
            }
            .background {
                ChatPageLifecycleDriver(
                    store: store,
                    scene: scene,
                    scroll: scroll,
                    isComposerFocused: $isComposerFocused,
                    onOlderPagingDragRetry: onOlderPagingDragRetry,
                    onSessionKeyChanged: onSessionKeyChanged
                )
            }
            #if canImport(UIKit)
            .background {
                ChatCompactFloatingAndKeyboardDriver(
                    compactFloating: compactFloating,
                    windowBox: windowBox,
                    reduceMotion: reduceMotion,
                    isKeyboardActive: isKeyboardActive,
                    compactFloatingInputs: compactFloatingInputs,
                    isSoftwareKeyboardCoveringComposer: $isSoftwareKeyboardCoveringComposer,
                    isComposerFocused: $isComposerFocused
                )
            }
            #endif
    }
}

/// Invisible leaf owning `FreshRowsKey`, `activeMessages.isEmpty` render-window anchoring, and
/// `WorkItemsMessageRefreshTrigger` so none of them are computed inside `ChatFeatureView.body`.
private struct ChatFreshRowsAndWorkItemsObserver: View {
    let scene: SceneSession
    @Binding var freshRows: ChatFreshRows
    @Binding var renderWindow: ChatRenderWindow

    var body: some View {
        let messages = scene.activeMessages
        let sessionKey = scene.activeSessionKey
        let freshKey = FreshRowsKey(
            sessionKey: sessionKey,
            ids: ChatRowKeys.keyedSlice(of: messages, startIndex: max(0, messages.count - 4)).map(\.id)
        )
        let workItemsTrigger = WorkItemsMessageRefreshTrigger(
            sessionKey: sessionKey,
            messageCount: messages.count
        )
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: freshKey, initial: true) { _, key in
                let latest = scene.activeMessages
                let start = max(0, latest.count - ChatRenderWindow.pageSize)
                freshRows.observe(
                    ChatRowKeys.keyedSlice(of: latest, startIndex: start).map(\.id),
                    sessionKey: key.sessionKey
                )
            }
            .onChange(of: messages.isEmpty, initial: true) { _, _ in
                renderWindow.anchor(scene.activeMessages, sessionKey: scene.activeSessionKey)
            }
            .task(id: scene.selectedWorkspaceJid) {
                if let wsJid = scene.selectedWorkspaceJid {
                    await scene.accountSession?.loadWorkspaceWorkItems(workspaceJid: wsJid)
                }
            }
            .onChange(of: workItemsTrigger) { old, new in
                if new.shouldRefresh(after: old),
                   let wsJid = scene.selectedWorkspaceJid,
                   scene.selectedWorkspace?.workMode == "multi" {
                    Task { [account = scene.accountSession] in
                        await account?.loadWorkspaceWorkItems(workspaceJid: wsJid)
                    }
                }
            }
    }
}

/// Isolates pure side-effect lifecycle & scene-phase subscriptions out of `ChatFeatureView.body`.
private struct ChatPageLifecycleDriver: View {
    @Environment(\.hcScenePhase) private var scenePhase
    let store: AppStore
    let scene: SceneSession
    let scroll: ChatScrollController
    @Binding var isComposerFocused: Bool
    let onOlderPagingDragRetry: () -> Void
    let onSessionKeyChanged: (_ oldKey: String?) -> Void

    private var appLock: AppLockCoordinator { AppLockCoordinator.shared }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task { await store.loadChatSkillsIfNeeded() }
            .onChange(of: scroll.scrollActionCount) { _, _ in
                HCHaptics.light()
            }
            .onChange(of: scroll.olderPagingDragRetryCount) { _, _ in
                onOlderPagingDragRetry()
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                switch phase {
                case .background:
                    // Capture the reading position before iOS may reclaim rows or the process.
                    scroll.handle(.sceneEnteredBackground)
                case .inactive:
                    scroll.handle(.sceneBecameInactive)
                case .active:
                    scroll.handle(.sceneBecameActive)
                }
            }
            .onChange(of: appLock.isLocked, initial: true) { _, locked in
                scroll.handle(.lockChanged(isLocked: locked))
            }
            .onChange(of: store.focusComposerTrigger) { _, _ in
                isComposerFocused = true
            }
            .onChange(of: scene.activeSessionKey) { oldKey, _ in
                onSessionKeyChanged(oldKey)
            }
            .onDisappear {
                // Leaving the conversation (back to the list, switching tabs) keeps the spot.
                scroll.handle(.disappeared)
                store.isChatKeyboardActive = false
            }
    }
}

/// Pure Split View / scene-deactivation keyboard reset rule (FLP-533):
/// when a Split View window loses active focus (e.g. tapping a sibling app), immediately clear
/// software-keyboard coverage and composer focus so the floating composer drops cleanly to bottom.
enum HCSplitViewKeyboardResetPolicy {
    static func shouldClearKeyboardState(scenePhase: HCScenePhase) -> Bool {
        scenePhase != .active
    }
}

#if canImport(UIKit)
private struct ChatCompactFloatingAndKeyboardDriver: View {
    @Environment(\.hcScenePhase) private var scenePhase
    let compactFloating: HCCompactFloatingController
    let windowBox: ChatFeatureView.WeakWindowBox
    let reduceMotion: Bool
    let isKeyboardActive: Bool
    let compactFloatingInputs: () -> CompactFloatingChromeInputs
    @Binding var isSoftwareKeyboardCoveringComposer: Bool
    @Binding var isComposerFocused: Bool

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background { HCChatWindowAnchor(windowBox: windowBox) }
            .background {
                ChatCompactFloatingObservers(controller: compactFloating) {
                    _ = compactFloating.handleFocusOrDraftSettled(inputs: compactFloatingInputs())
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                isSoftwareKeyboardCoveringComposer = HCKeyboardFramePolicy.coversComposer(note, in: windowBox.window)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                isSoftwareKeyboardCoveringComposer = false
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                isSoftwareKeyboardCoveringComposer = false
            }
            .onChange(of: scenePhase) { _, phase in
                guard HCSplitViewKeyboardResetPolicy.shouldClearKeyboardState(scenePhase: phase) else { return }
                if isSoftwareKeyboardCoveringComposer {
                    isSoftwareKeyboardCoveringComposer = false
                }
                if isComposerFocused {
                    isComposerFocused = false
                }
                windowBox.window?.endEditing(true)
            }
            .onChange(of: isKeyboardActive) { wasActive, nowActive in
                if wasActive && !nowActive {
                    withAnimation(HCMotion.resolve(HCMotion.composerChrome, reduceMotion: reduceMotion)) {
                        _ = compactFloating.handleFocusOrDraftSettled(inputs: compactFloatingInputs())
                    }
                }
            }
    }
}
#endif
