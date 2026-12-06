import Foundation
import Observation
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

@MainActor
@Observable
public final class AppStore {
    public enum ConnectionState: Equatable {
        case signedOut
        case authenticating
        case connected(demo: Bool)
    }

    // MARK: - Appearance, iCloud Sync & Navigation

    public var appearance: AppearancePreferences {
        didSet {
            guard !isApplyingCloudSnapshot else { return }
            appearanceUpdatedAt = Date().timeIntervalSince1970
            saveAppearance()
            pushCloudSnapshotIfEnabled()
        }
    }
    public var iCloudSyncEnabled: Bool = true {
        didSet {
            userDefaults.set(iCloudSyncEnabled, forKey: Self.iCloudSyncEnabledKey)
            if iCloudSyncEnabled, cloudSyncEngine.isAvailable {
                syncWithCloudNow(showFeedback: false)
            }
        }
    }
    public var hapticsEnabled: Bool = true {
        didSet {
            userDefaults.set(hapticsEnabled, forKey: Self.hapticsEnabledKey)
            HCHaptics.isEnabled = hapticsEnabled
        }
    }
    public var voicePreferences: HCVoicePreferences = HCVoicePreferences() {
        didSet {
            guard !isInitializing else { return }
            saveVoicePreferences()
        }
    }
    public var serverAudioTranscribeStatus: AudioTranscribeStatus = AudioTranscribeStatus(configured: false, model: nil)
    public var isCloudSyncAvailable: Bool {
        cloudSyncEngine.isAvailable
    }
    public var iCloudKeychainEnabled: Bool = false {
        didSet {
            userDefaults.set(iCloudKeychainEnabled, forKey: Self.iCloudKeychainEnabledKey)
            guard !isInitializing else { return }
            do {
                try keychain.setSynchronizable(iCloudKeychainEnabled)
            } catch {
                showToast("iCloud 钥匙串同步切换失败：\(error.localizedDescription)")
            }
        }
    }
    public var savedServerBookmarks: [SavedServerBookmark] = []
    public var favoriteModelKeys: [String] = []
    public var lastCloudSyncAt: Date?
    public var selectedTab: AppTab = .chat
    public var platformPath: [PlatformDestination] = []
    public var selectedPlatformDestination: PlatformDestination? = .appearance

    // MARK: - Auth & Connection

    public var connectionState: ConnectionState = .signedOut
    public var serverURLString: String = ""
    public var currentUser: UserPublic?
    public var mfaChallenge: String?
    public var pendingPairConfirmation: HCPairConfirmation?
    public var authError: String?
    public var wsConnected: Bool = false

    // MARK: - Workspaces, Sessions & Chat

    public var workspaces: [WorkspaceGroup] = []
    public var sessionsByWorkspace: [String: [SessionInfo]] = [:]
    public var expandedWorkspaces: Set<String> = []
    public var selectedWorkspaceJid: String?
    public var selectedSessionId: String?

    public var messagesBySessionKey: [String: [ChatMessage]] = [:]
    public var hasMoreMessagesBySessionKey: [String: Bool] = [:]
    public var isLoadingOlderMessages: Bool = false
    public var reducerBySessionKey: [String: StreamTurnReducer] = [:]
    public var followUpsBySessionKey: [String: [QueuedFollowUp]] = [:]
    public var activeRunIdBySessionKey: [String: String] = [:]
    public var turnTracesByKey: [String: TurnTraceData] = [:]
    public var turnTraceLoadingKeys: Set<String> = []
    public var turnTraceFailedKeys: Set<String> = []
    public var actingFollowUpIds: Set<String> = []
    public var contextUsageBySessionKey: [String: ContextUsage] = [:]
    public var filesByWorkspace: [String: [WorkspaceFileEntry]] = [:]
    public var currentFilesSubpathByWorkspace: [String: String] = [:]
    public var isLoadingFiles: Bool = false
    public var modelOptionsByWorkspace: [String: [ModelOptionItem]] = [:]
    public var modelSelectionBySessionKey: [String: SessionModelSelectionState] = [:]
    public var modelSummaryBySessionKey: [String: SessionModelSummary] = [:]

    public var composerText: String = "" {
        didSet {
            guard !isApplyingCloudSnapshot, !isSwitchingSessionDraft, let key = activeSessionKey else { return }
            let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                draftsBySessionKey.removeValue(forKey: key)
            } else {
                draftsBySessionKey[key] = SyncedDraft(text: composerText, updatedAt: Date().timeIntervalSince1970)
            }
            scheduleDebouncedDraftPersistence()
        }
    }
    public var composerAttachments: [OutgoingImageAttachment] = []
    public var composerFollowUpMode: FollowUpMode = .queue
    public var scrollToBottomTrigger: Int = 0
    public var openChatDetailTrigger: Int = 0
    public var showQuickSwitcher: Bool = false
    public var pendingOpenChatDetail: Bool = false
    public var isSending: Bool = false
    public var isLoadingSessions: Bool = false
    public var isLoadingModelSelection: Bool = false
    public var modelSelectionError: String?
    public var isCreatingSession: Bool = false
    public var isUploadingFile: Bool = false
    public var isAuthenticatingPasskey: Bool = false
    public var chatError: String?
    public var inspectorPresented: Bool = false
    public var visibleSessionLimitByWorkspace: [String: Int] = [:]
    public static let initialSessionsPerWorkspace = 6
    public static let sessionsPageStep = 10
    public var isChatKeyboardActive: Bool = false

    // MARK: - Full Platform Domains (1:1 with HappyClaw Web)

    public var agentProfiles: [AgentProfile] = []
    public var automations: [AutomationItem] = []
    public var automationRunsById: [String: [AutomationRunRecord]] = [:]
    public var workItems: [WorkItem] = []
    public var memoryItems: [WorkspaceMemoryItem] = []
    public var skills: [SkillItem] = []
    public var mcpServers: [McpServerItem] = []
    public var plugins: [PluginItem] = []
    public var channelAccounts: [ChannelAccountItem] = []
    public var usageSummary: UsageSummary?
    public var billingBalance: BillingBalance?
    public var monitorStatus: MonitorSystemStatus?

    /// Per-session quoted reply state so switching sessions (even across compact NavigationStack pushes)
    /// can never leak a quoted message from session A into session B.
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

    public var platformToast: String?
    public var isRefreshingDomain: Bool = false
    public var isLoadingAgents: Bool = false
    public var isLoadingAutomations: Bool = false
    public var isLoadingCapabilities: Bool = false
    public var isLoadingObservability: Bool = false
    var loadedPlatformCounts: Set<PlatformDestination> = []
    var loadedMemoryWorkspaceJid: String?

    let keychain: any CredentialStoring
    let userDefaults: UserDefaults
    let cloudSyncEngine: CloudSyncEngine
    let urlSession: URLSession
    let enableWebSocket: Bool
    let stateCacheDirectory: URL?
    let refreshCoalescer = HCCoalescedRefresh()
    var backgroundWarmupTask: Task<Void, Never>?
    var socketSyncTasks: [UUID: Task<Void, Never>] = [:]
    var pendingStreamDeltas: [String: [StreamEventPayload]] = [:]
    var streamFlushTask: Task<Void, Never>?
    var lastStreamFlushAt: TimeInterval = 0
    var apiClient: HappyClawAPIClient?
    var wsClient: HappyClawWebSocketClient?
    @ObservationIgnored var wsListenerTask: Task<Void, Never>?
    var lastAppActiveRefreshAt: ContinuousClock.Instant?
    var draftSaveTask: Task<Void, Never>?
    var cloudObserver: (any NSObjectProtocol)?
    var passkeyCoordinator: PasskeyAuthCoordinator?
    var isInitializing = true
    var isApplyingCloudSnapshot = false
    public var cloudSyncedCrashSummary: String?
    let cloudStore: any KeyValueCloudStoring
    var isSwitchingSessionDraft = false
    var appearanceUpdatedAt: TimeInterval = 0
    var selectionUpdatedAt: TimeInterval = 0
    var draftsBySessionKey: [String: SyncedDraft] = [:]
    var pinnedSessionsByKey: [String: SyncedSessionPin] = [:]
    var modelSelectionRequestGenBySessionKey: [String: Int] = [:]
    var syntheticReplyIdBySessionKey: [String: String] = [:]
    var unmatchedAssistantMessageIdBySessionKey: [String: String] = [:]
    static let appearanceDefaultsKey = "happyclaw.ios.appearance.v1"
    static let hapticsEnabledKey = "happyclaw.ios.haptics_enabled.v1"
    static let iCloudSyncEnabledKey = "happyclaw.ios.icloud_sync_enabled.v1"
    static let iCloudKeychainEnabledKey = "happyclaw.ios.icloud_keychain_enabled.v1"
    static let bookmarksDefaultsKey = "happyclaw.ios.server_bookmarks.v1"
    static let favoriteModelsDefaultsKey = "happyclaw.ios.favorite_models.v1"
    static let localDraftsDefaultsKey = "happyclaw.ios.local_drafts.v1"
    static let localPinnedSessionsDefaultsKey = "happyclaw.ios.local_pinned_sessions.v1"
    static let expandedWorkspacesDefaultsKey = "happyclaw.ios.expanded_workspaces.v1"
    static let lastWorkspaceDefaultsKey = "happyclaw.ios.last_workspace.v1"
    static let lastSessionDefaultsKey = "happyclaw.ios.last_session.v1"

    public init(
        keychain: any CredentialStoring = KeychainStore(),
        userDefaults: UserDefaults = .standard,
        cloudStore: any KeyValueCloudStoring = UbiquitousKeyValueStoreAdapter(),
        urlSession: URLSession = HappyClawAPIClient.defaultSession,
        stateCacheDirectory: URL? = nil,
        autoRestore: Bool = true,
        enableWebSocket: Bool = true
    ) {
        self.keychain = keychain
        self.userDefaults = userDefaults
        self.cloudStore = cloudStore
        self.cloudSyncEngine = CloudSyncEngine(store: cloudStore)
        self.urlSession = urlSession
        self.stateCacheDirectory = stateCacheDirectory
        self.enableWebSocket = enableWebSocket
        self.appearance = Self.loadAppearance(from: userDefaults)
        if userDefaults.object(forKey: Self.hapticsEnabledKey) != nil {
            self.hapticsEnabled = userDefaults.bool(forKey: Self.hapticsEnabledKey)
        } else {
            self.hapticsEnabled = true
        }
        HCHaptics.isEnabled = self.hapticsEnabled
        if !cloudStore.isAvailable {
            self.iCloudSyncEnabled = false
        } else if userDefaults.object(forKey: Self.iCloudSyncEnabledKey) != nil {
            self.iCloudSyncEnabled = userDefaults.bool(forKey: Self.iCloudSyncEnabledKey)
        }
        if userDefaults.object(forKey: Self.iCloudKeychainEnabledKey) != nil {
            self.iCloudKeychainEnabled = userDefaults.bool(forKey: Self.iCloudKeychainEnabledKey)
        } else {
            self.iCloudKeychainEnabled = keychain.isSynchronizableStored
        }
        self.savedServerBookmarks = Self.loadBookmarks(from: userDefaults)
        self.favoriteModelKeys = userDefaults.stringArray(forKey: Self.favoriteModelsDefaultsKey) ?? []
        self.voicePreferences = Self.loadVoicePreferences(from: userDefaults)
        self.draftsBySessionKey = Self.loadLocalDrafts(from: userDefaults)
        self.pinnedSessionsByKey = Self.loadLocalPinnedSessions(from: userDefaults)
        if let savedExpanded = userDefaults.stringArray(forKey: Self.expandedWorkspacesDefaultsKey) {
            self.expandedWorkspaces = Set(savedExpanded)
        }
        self.isInitializing = false

        if self.iCloudSyncEnabled && cloudStore.isAvailable {
            syncWithCloudNow(showFeedback: false)
        }
        installCloudSyncObserver()
        wireAPNsCallbacks()
        if enableWebSocket {
            HCNetworkPathMonitor.shared.start { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    await self.handleAppDidBecomeActive()
                }
            }
        }

        if autoRestore {
            if ProcessInfo.processInfo.arguments.contains("--demo") {
                enterDemoMode()
            } else {
                restoreSavedSession()
            }
        }
    }

    deinit {
        wsListenerTask?.cancel()
    }

    // MARK: - Derived State

    public var isDemoMode: Bool {
        if case .connected(demo: true) = connectionState { return true }
        return false
    }

    public var selectedWorkspace: WorkspaceGroup? {
        workspaces.first { $0.jid == selectedWorkspaceJid }
    }

    public var selectedSession: SessionInfo? {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return nil }
        return sessionsByWorkspace[wsJid]?.first { $0.id == sid }
    }

    public var activeSessionKey: String? {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return nil }
        return SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
    }

    public var activeMessages: [ChatMessage] {
        guard let key = activeSessionKey else { return [] }
        let raw = messagesBySessionKey[key] ?? []
        let queuedIds = Set((followUpsBySessionKey[key] ?? []).map(\.id))
        let visible = raw.filter { message in
            if message.isHiddenFollowUpInTimeline { return false }
            if !message.isFromMe && queuedIds.contains(message.id) { return false }
            return true
        }
        return visible.sorted { lhs, rhs in
            let lTs = lhs.displayTimestamp
            let rTs = rhs.displayTimestamp
            if lTs == rTs {
                return lhs.id < rhs.id
            }
            return lTs < rTs
        }
    }

    public var activeFollowUps: [QueuedFollowUp] {
        guard let key = activeSessionKey else { return [] }
        return followUpsBySessionKey[key] ?? []
    }

    public var activeRunId: String? {
        guard let key = activeSessionKey else { return nil }
        return activeRunIdBySessionKey[key]
    }

    public func turnTraceCacheKey(chatJid: String, turnId: String) -> String {
        "\(chatJid)::\(turnId)"
    }

    public func turnTrace(for message: ChatMessage) -> TurnTraceData? {
        guard let turnId = message.turnId, !turnId.isEmpty else { return nil }
        let chatJid = activeSessionKey ?? message.chatJid
        return turnTracesByKey[turnTraceCacheKey(chatJid: chatJid, turnId: turnId)]
            ?? turnTracesByKey[turnTraceCacheKey(chatJid: message.chatJid, turnId: turnId)]
    }

    public func isLoadingTurnTrace(for message: ChatMessage) -> Bool {
        guard let turnId = message.turnId, !turnId.isEmpty else { return false }
        let chatJid = activeSessionKey ?? message.chatJid
        return turnTraceLoadingKeys.contains(turnTraceCacheKey(chatJid: chatJid, turnId: turnId))
    }

    public func didFailTurnTrace(for message: ChatMessage) -> Bool {
        guard let turnId = message.turnId, !turnId.isEmpty else { return false }
        let chatJid = activeSessionKey ?? message.chatJid
        return turnTraceFailedKeys.contains(turnTraceCacheKey(chatJid: chatJid, turnId: turnId))
    }

    public var activeHasMoreMessages: Bool {
        guard let key = activeSessionKey else { return false }
        return hasMoreMessagesBySessionKey[key] ?? false
    }

    public var activeReducer: StreamTurnReducer {
        guard let key = activeSessionKey else { return StreamTurnReducer() }
        return reducerBySessionKey[key] ?? StreamTurnReducer()
    }

    public var activeContextUsage: ContextUsage? {
        guard let key = activeSessionKey else { return nil }
        return contextUsageBySessionKey[key]
    }

    public var activeModelSelection: SessionModelSelectionState? {
        if let key = activeSessionKey, let selection = modelSelectionBySessionKey[key] {
            return selection
        }
        return isDemoMode ? HappyClawFixtures.demoModelSelectionState : nil
    }

    public var activeModelSummary: SessionModelSummary {
        let fallback = isDemoMode
            ? SessionModelSummary(connectionName: "Anthropic Official", model: "claude-opus-4-6", effort: "high")
            : SessionModelSummary(connectionName: "默认连接", model: "默认模型", effort: nil)
        guard let key = activeSessionKey else {
            return fallback
        }
        return modelSummaryBySessionKey[key] ?? fallback
    }

    public var activeModelOptions: [ModelOptionItem] {
        guard let wsJid = selectedWorkspaceJid else {
            return isDemoMode ? HappyClawFixtures.modelOptions : (modelOptionsByWorkspace.values.first(where: { !$0.isEmpty }) ?? [])
        }
        let list = modelOptionsByWorkspace[wsJid] ?? []
        if !list.isEmpty {
            return list
        }
        if isDemoMode {
            return HappyClawFixtures.modelOptions
        }
        return modelOptionsByWorkspace.values.first(where: { !$0.isEmpty }) ?? []
    }

    public var activeFiles: [WorkspaceFileEntry] {
        guard let wsJid = selectedWorkspaceJid else { return [] }
        return filesByWorkspace[wsJid] ?? []
    }

    // MARK: - Persistence

    static func loadAppearance(from defaults: UserDefaults) -> AppearancePreferences {
        guard let data = defaults.data(forKey: appearanceDefaultsKey),
              let decoded = try? JSONDecoder().decode(AppearancePreferences.self, from: data)
        else {
            return AppearancePreferences()
        }
        return decoded
    }

    func saveAppearance() {
        if let data = try? JSONEncoder().encode(appearance) {
            userDefaults.set(data, forKey: Self.appearanceDefaultsKey)
        }
    }

    static func loadBookmarks(from defaults: UserDefaults) -> [SavedServerBookmark] {
        guard let data = defaults.data(forKey: bookmarksDefaultsKey),
              let decoded = try? JSONDecoder().decode([SavedServerBookmark].self, from: data)
        else {
            return []
        }
        return decoded
    }

    func saveBookmarksLocally() {
        if let data = try? JSONEncoder().encode(savedServerBookmarks) {
            userDefaults.set(data, forKey: Self.bookmarksDefaultsKey)
        }
    }

    func recordServerBookmark(serverURL: String, username: String) {
        let entry = SavedServerBookmark(
            serverURL: serverURL,
            username: username,
            lastUsedAt: Date().timeIntervalSince1970
        )
        savedServerBookmarks.removeAll { $0.serverURL.lowercased() == serverURL.lowercased() }
        savedServerBookmarks.insert(entry, at: 0)
        if savedServerBookmarks.count > CloudSyncEngine.maxBookmarks {
            savedServerBookmarks = Array(savedServerBookmarks.prefix(CloudSyncEngine.maxBookmarks))
        }
        saveBookmarksLocally()
        pushCloudSnapshotIfEnabled()
    }

    public func removeServerBookmark(_ bookmark: SavedServerBookmark) {
        savedServerBookmarks.removeAll { $0.id == bookmark.id }
        saveBookmarksLocally()
        pushCloudSnapshotIfEnabled()
    }

    public struct PinnedSessionEntry: Identifiable, Sendable {
        public var id: String { "\(workspace.jid)#agent:\(session.id)" }
        public let workspace: WorkspaceGroup
        public let session: SessionInfo
    }

    /// Cross-workspace pinned sessions ordered by newest `pinnedAt` first so pinned chats
    /// stay immediately reachable even when their parent workspace section is collapsed.
    public var pinnedSessionEntries: [PinnedSessionEntry] {
        var entries: [PinnedSessionEntry] = []
        for ws in workspaces {
            for session in (sessionsByWorkspace[ws.jid] ?? []) where session.isPinned {
                entries.append(PinnedSessionEntry(workspace: ws, session: session))
            }
        }
        return entries.sorted { lhs, rhs in
            let lp = lhs.session.pinnedAt ?? ""
            let rp = rhs.session.pinnedAt ?? ""
            if lp != rp { return lp > rp }
            let lt = lhs.session.lastActiveAt ?? lhs.session.createdAt
            let rt = rhs.session.lastActiveAt ?? rhs.session.createdAt
            if lt != rt { return lt > rt }
            return lhs.id < rhs.id
        }
    }

    func currentLocalSnapshot() -> CloudSyncSnapshot {
        CloudSyncSnapshot(
            appearance: appearance,
            appearanceUpdatedAt: appearanceUpdatedAt,
            bookmarks: savedServerBookmarks,
            drafts: draftsBySessionKey,
            pinnedSessions: pinnedSessionsByKey,
            lastWorkspaceJid: isDemoMode ? nil : selectedWorkspaceJid,
            lastSessionId: isDemoMode ? nil : selectedSessionId,
            selectionUpdatedAt: selectionUpdatedAt
        )
    }

    func scheduleDebouncedDraftPersistence() {
        saveLocalDrafts()
        guard !isDemoMode, iCloudSyncEnabled, cloudSyncEngine.isAvailable else { return }
        draftSaveTask?.cancel()
        draftSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            self.pushCloudSnapshotIfEnabled()
        }
    }

    func pushCloudSnapshotIfEnabled() {
        guard iCloudSyncEnabled, cloudSyncEngine.isAvailable, !isInitializing, !isApplyingCloudSnapshot else { return }
        let normalized = cloudSyncEngine.saveSnapshot(currentLocalSnapshot())
        savedServerBookmarks = normalized.bookmarks
        draftsBySessionKey = normalized.drafts
        lastCloudSyncAt = Date()
    }

    public func syncWithCloudNow(showFeedback: Bool = true) {
        guard iCloudSyncEnabled, cloudSyncEngine.isAvailable else {
            if showFeedback && !cloudSyncEngine.isAvailable {
                showToast("当前构建未启用 iCloud 同步权限")
            }
            return
        }
        let local = currentLocalSnapshot()
        let merged: CloudSyncSnapshot
        if let remote = cloudSyncEngine.loadRemoteSnapshot() {
            merged = CloudSyncEngine.merge(local: local, remote: remote)
        } else {
            merged = CloudSyncEngine.normalize(local)
        }

        isApplyingCloudSnapshot = true
        if let mergedAppearance = merged.appearance {
            appearance = mergedAppearance
            appearanceUpdatedAt = merged.appearanceUpdatedAt
            saveAppearance()
        }
        savedServerBookmarks = merged.bookmarks
        saveBookmarksLocally()
        draftsBySessionKey = merged.drafts
        let previousPins = pinnedSessionsByKey
        pinnedSessionsByKey = merged.pinnedSessions
        saveLocalPinnedSessions()
        applySyncedSessionPinsToLoadedSessions(previousPins: previousPins, mergedPins: merged.pinnedSessions)
        selectionUpdatedAt = merged.selectionUpdatedAt
        if !isDemoMode, let key = activeSessionKey, let syncedDraft = draftsBySessionKey[key], composerText.isEmpty {
            composerText = syncedDraft.text
        }
        isApplyingCloudSnapshot = false

        _ = cloudSyncEngine.saveSnapshot(merged)
        lastCloudSyncAt = Date()
        if showFeedback {
            showToast("已完成 iCloud 同步")
        }
    }

    static func loadLocalDrafts(from defaults: UserDefaults) -> [String: SyncedDraft] {
        guard let data = defaults.data(forKey: localDraftsDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: SyncedDraft].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    func saveLocalDrafts() {
        let normalized = CloudSyncEngine.normalize(CloudSyncSnapshot(drafts: draftsBySessionKey)).drafts
        draftsBySessionKey = normalized
        if let data = try? JSONEncoder().encode(normalized) {
            userDefaults.set(data, forKey: Self.localDraftsDefaultsKey)
        }
    }

    static func loadLocalPinnedSessions(from defaults: UserDefaults) -> [String: SyncedSessionPin] {
        guard let data = defaults.data(forKey: localPinnedSessionsDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: SyncedSessionPin].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    func saveLocalPinnedSessions() {
        let normalized = CloudSyncEngine.normalize(CloudSyncSnapshot(pinnedSessions: pinnedSessionsByKey)).pinnedSessions
        pinnedSessionsByKey = normalized
        if let data = try? JSONEncoder().encode(normalized) {
            userDefaults.set(data, forKey: Self.localPinnedSessionsDefaultsKey)
        }
    }

    /// Updates local & iCloud pin cache from authoritative HappyClaw server session payloads
    /// so changes made on Web or IM never get clobbered by stale iCloud KVS entries.
    func reconcileServerSessionPins(workspaceJid: String, sessions: [SessionInfo]) {
        guard !isDemoMode else { return }
        let now = Date().timeIntervalSince1970
        var didMutate = false
        for session in sessions {
            let key = "\(workspaceJid)#agent:\(session.id)"
            let existing = pinnedSessionsByKey[key]
            if existing == nil || existing?.pinned != session.isPinned || existing?.pinnedAt != session.pinnedAt {
                let nextUpdatedAt = max(now, (existing?.updatedAt ?? 0) + 0.001)
                pinnedSessionsByKey[key] = SyncedSessionPin(
                    pinned: session.isPinned,
                    pinnedAt: session.pinnedAt,
                    updatedAt: nextUpdatedAt
                )
                didMutate = true
            }
        }
        if didMutate {
            saveLocalPinnedSessions()
            pushCloudSnapshotIfEnabled()
        }
    }

    /// Reconciles cloud-synced session pins into loaded workspace sessions and propagates
    /// strictly newer remote pin changes to the HappyClaw server. Never swallows errors:
    /// if the server rejects a remote pin sync, rolls back local UI + KVS with a newer
    /// tombstone timestamp, logs to `HCDiagnosticsLog`, and alerts the user.
    func applySyncedSessionPinsToLoadedSessions(
        previousPins: [String: SyncedSessionPin],
        mergedPins: [String: SyncedSessionPin]
    ) {
        var serverSyncQueue: [(workspaceJid: String, sessionId: String, sessionName: String, pinned: Bool, priorPinned: Bool, priorPinnedAt: String?, appliedUpdatedAt: TimeInterval)] = []
        for (wsJid, sessions) in sessionsByWorkspace {
            var changed = false
            let nextSessions = sessions.map { session -> SessionInfo in
                let key = "\(wsJid)#agent:\(session.id)"
                guard let pin = mergedPins[key] else { return session }
                let prevUpdatedAt = previousPins[key]?.updatedAt ?? 0
                let isStrictlyNewer = pin.updatedAt > prevUpdatedAt
                guard isStrictlyNewer else { return session }
                if session.isPinned != pin.pinned {
                    changed = true
                    if !isDemoMode {
                        serverSyncQueue.append((
                            wsJid,
                            session.id,
                            session.name,
                            pin.pinned,
                            session.isPinned,
                            session.pinnedAt,
                            pin.updatedAt
                        ))
                    }
                    return session.withPinnedAt(pin.pinned ? (pin.pinnedAt ?? ISO8601DateFormatter().string(from: Date())) : nil)
                }
                return session
            }
            if changed {
                sessionsByWorkspace[wsJid] = SessionOrdering.sort(nextSessions)
            }
        }
        if !serverSyncQueue.isEmpty, let client = apiClient {
            let pending = serverSyncQueue
            Task { @MainActor [weak self] in
                await self?.pushRemoteSessionPinQueue(pending, client: client)
            }
        }
    }

    @discardableResult
    func pushRemoteSessionPinQueue(
        _ pending: [(workspaceJid: String, sessionId: String, sessionName: String, pinned: Bool, priorPinned: Bool, priorPinnedAt: String?, appliedUpdatedAt: TimeInterval)],
        client: HappyClawAPIClient
    ) async -> Int {
        var failedCount = 0
        for item in pending {
            let pinKey = "\(item.workspaceJid)#agent:\(item.sessionId)"
            do {
                let serverPinnedAt = try await client.setSessionPinned(
                    workspaceJid: item.workspaceJid,
                    sessionId: item.sessionId,
                    pinned: item.pinned
                )
                let synced = (sessionsByWorkspace[item.workspaceJid] ?? []).map {
                    $0.id == item.sessionId ? $0.withPinnedAt(serverPinnedAt) : $0
                }
                sessionsByWorkspace[item.workspaceJid] = SessionOrdering.sort(synced)
                let confirmedTs = max(Date().timeIntervalSince1970, item.appliedUpdatedAt + 0.001)
                pinnedSessionsByKey[pinKey] = SyncedSessionPin(
                    pinned: item.pinned,
                    pinnedAt: serverPinnedAt,
                    updatedAt: confirmedTs
                )
            } catch {
                failedCount += 1
                HCDiagnosticsLog.shared.record(
                    category: .http,
                    level: .error,
                    title: "iCloud 置顶状态同步至服务端失败",
                    detail: "\(item.sessionName): \(error.localizedDescription)"
                )
                // Roll back local UI and stamp a strictly newer KVS tombstone so the failed pin does not resurrect.
                let reverted = (sessionsByWorkspace[item.workspaceJid] ?? []).map {
                    $0.id == item.sessionId ? $0.withPinnedAt(item.priorPinnedAt) : $0
                }
                sessionsByWorkspace[item.workspaceJid] = SessionOrdering.sort(reverted)
                let rollbackTs = max(Date().timeIntervalSince1970, item.appliedUpdatedAt + 0.001)
                pinnedSessionsByKey[pinKey] = SyncedSessionPin(
                    pinned: item.priorPinned,
                    pinnedAt: item.priorPinnedAt,
                    updatedAt: rollbackTs
                )
                showToast("同步置顶「\(item.sessionName)」失败：\(error.localizedDescription)")
            }
        }
        saveLocalPinnedSessions()
        pushCloudSnapshotIfEnabled()
        if !isDemoMode {
            HCStateCache.saveIfChanged("sessions_by_workspace", value: sessionsByWorkspace, in: stateCacheDirectory)
        }
        return failedCount
    }

    public func toggleWorkspaceExpanded(_ workspaceJid: String) {
        if expandedWorkspaces.contains(workspaceJid) {
            expandedWorkspaces.remove(workspaceJid)
        } else {
            expandedWorkspaces.insert(workspaceJid)
            if !isDemoMode, (sessionsByWorkspace[workspaceJid]?.isEmpty ?? true) {
                Task { await refreshSessions(workspaceJid: workspaceJid) }
            }
        }
        userDefaults.set(Array(expandedWorkspaces), forKey: Self.expandedWorkspacesDefaultsKey)
    }

    public func isWorkspaceExpanded(_ workspaceJid: String) -> Bool {
        expandedWorkspaces.contains(workspaceJid)
    }

    public func visibleSessionLimit(for workspaceJid: String) -> Int {
        visibleSessionLimitByWorkspace[workspaceJid] ?? Self.initialSessionsPerWorkspace
    }

    public func showMoreSessions(in workspaceJid: String) {
        let current = visibleSessionLimit(for: workspaceJid)
        visibleSessionLimitByWorkspace[workspaceJid] = current + Self.sessionsPageStep
    }

    public func collapseSessionsPage(in workspaceJid: String) {
        visibleSessionLimitByWorkspace[workspaceJid] = Self.initialSessionsPerWorkspace
    }

    public func draftText(for workspaceJid: String, sessionId: String) -> String? {
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        let text = draftsBySessionKey[key]?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty == false) ? text : nil
    }

    public func requestScrollToBottom() {
        scrollToBottomTrigger &+= 1
    }

    /// Switch to the Chat tab and force compact NavigationSplitView into the `.detail` column.
    public func openChatDetail() {
        selectedTab = .chat
        pendingOpenChatDetail = true
        openChatDetailTrigger &+= 1
    }

    /// Guarded entry point for ⌘K quick switcher so locked app states can never present sheets over App Lock.
    public func requestOpenQuickSwitcher(isAppLocked: Bool = AppLockCoordinator.shared.isLocked) {
        guard !isAppLocked else {
            showQuickSwitcher = false
            return
        }
        selectedTab = .chat
        showQuickSwitcher = true
    }

    /// Immediately dismisses sensitive overlays (sheets/inspector) when App Lock engages.
    public func dismissTransientOverlaysForAppLock() {
        showQuickSwitcher = false
        inspectorPresented = false
    }

    public func currentFilesSubpath(for workspaceJid: String) -> String {
        currentFilesSubpathByWorkspace[workspaceJid] ?? ""
    }

    public func browseWorkspaceFiles(subpath: String) async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return }
        let normalized = subpath
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        currentFilesSubpathByWorkspace[wsJid] = normalized
        guard !isDemoMode, let client = apiClient else { return }
        isLoadingFiles = true
        defer { isLoadingFiles = false }
        do {
            let entries = try await client.fetchFiles(workspaceJid: wsJid, sessionId: sid, subpath: normalized)
            filesByWorkspace[wsJid] = entries
        } catch {
            chatError = "加载文件列表失败：\(error.localizedDescription)"
        }
    }

    public func insertFileReferenceToComposer(_ path: String) {
        let token = "@\"\(path)\""
        if composerText.isEmpty {
            composerText = "\(token) "
        } else if composerText.hasSuffix(" ") || composerText.hasSuffix("\n") {
            composerText += "\(token) "
        } else {
            composerText += " \(token) "
        }
        showToast("已插入文件引用 \(token)")
    }

    // MARK: - Passkey & APNs

    public func probeServerConnection(serverURL rawURL: String) async -> HappyClawAPIClient.ServerProbeResult {
        let normalized = normalizeServerURL(rawURL)
        guard let url = URL(string: normalized), url.scheme == "http" || url.scheme == "https", url.host != nil else {
            return .init(
                reachable: false,
                initialized: false,
                supportsApplePasskeyBridge: false,
                errorMessage: HappyClawAPIError.invalidBaseURL.errorDescription
            )
        }
        let client = HappyClawAPIClient(baseURL: url, session: urlSession, enableResponseCache: false)
        return await client.probeServer()
    }

    public func signInWithPasskey(serverURL rawURL: String) async {
        authError = nil
        let normalized = normalizeServerURL(rawURL)
        guard let url = URL(string: normalized), url.scheme == "https", let host = url.host, !host.isEmpty else {
            authError = PasskeyAuthError.invalidRelyingParty.errorDescription
            return
        }

        serverURLString = normalized
        isAuthenticatingPasskey = true
        connectionState = .authenticating
        defer { isAuthenticatingPasskey = false }

        let client = HappyClawAPIClient(baseURL: url, session: urlSession)
        apiClient = client
        let coordinator = PasskeyAuthCoordinator()
        passkeyCoordinator = coordinator
        defer { passkeyCoordinator = nil }

        do {
            let options = try await client.passkeyLoginOptions()
            do {
                let assertion = try await coordinator.assertPasskey(options: options, serverURL: url)
                let (user, token) = try await client.verifyPasskeyLogin(assertion: assertion)
                try? keychain.save(
                    ServerCredentials(serverURL: normalized, username: user.username, sessionToken: token),
                    synchronizable: iCloudKeychainEnabled
                )
                recordServerBookmark(serverURL: normalized, username: user.username)
                currentUser = user
                mfaChallenge = nil
                connectionState = .connected(demo: false)
                HCHaptics.success()
                await bootstrapConnectedState(baseURL: url, token: token)
            } catch PasskeyAuthError.domainNotAssociated, PasskeyAuthError.unsupportedPlatform {
                // Before opening ASWebAuthenticationSession, verify the server actually exposes
                // `/api/auth/passkey/apple-bridge` so stock servers don't get stuck on a 404 page.
                let probe = await client.probeServer()
                guard probe.supportsApplePasskeyBridge else {
                    connectionState = .signedOut
                    authError = "当前服务器尚未启用免配置通行密钥桥接（标准版 HappyClaw 请先切换「账号密码」登录，或升级至 Apple 增强版服务端）。"
                    return
                }
                let pairLink = try await coordinator.authenticateViaWebSession(serverURL: url)
                await redeemPairingLink(pairLink)
            }
        } catch PasskeyAuthError.cancelled {
            connectionState = .signedOut
        } catch {
            connectionState = .signedOut
            authError = error.localizedDescription
            showToast("通行密钥登录失败：\(error.localizedDescription)")
        }
    }

    public func enableAPNsPushNotifications() async {
        let granted = await APNsPushCenter.shared.requestAuthorizationAndRegister()
        guard granted else { return }
        if let hex = APNsPushCenter.shared.deviceTokenHex {
            await syncAPNsTokenToServer(hex)
        }
    }

    public func syncAPNsTokenToServer(_ deviceTokenHex: String) async {
        guard !isDemoMode, let client = apiClient else { return }
        let bundleId = Bundle.main.bundleIdentifier ?? "io.happyclaw.ios"
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        let result = await client.registerAPNsDeviceToken(
            deviceTokenHex,
            bundleId: bundleId,
            environment: env
        )
        APNsPushCenter.shared.updateServerRegistrationMessage(result.message)
        if result.serverAccepted {
            showToast("APNs 推送已激活")
        }
    }

    func wireAPNsCallbacks() {
        APNsPushCenter.shared.onTokenReceived = { [weak self] tokenHex in
            Task { @MainActor [weak self] in
                await self?.syncAPNsTokenToServer(tokenHex)
            }
        }
        APNsPushCenter.shared.onDeepLinkTapped = { [weak self] target in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let sid = target.sessionId, !sid.isEmpty {
                    await self.selectSession(workspaceJid: target.workspaceJid, sessionId: sid, switchToChat: true)
                } else if let first = self.sessionsByWorkspace[target.workspaceJid]?.first {
                    await self.selectSession(workspaceJid: target.workspaceJid, sessionId: first.id, switchToChat: true)
                }
            }
        }
    }

    func installCloudSyncObserver() {
        guard cloudSyncEngine.isAvailable else { return }
        cloudObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncWithCloudNow(showFeedback: false)
            }
        }
    }

    public static func favoriteModelKey(configId: String?, model: String) -> String {
        "\(configId ?? "default")::\(model)"
    }

    public func isFavoriteModel(_ option: ModelOptionItem) -> Bool {
        favoriteModelKeys.contains(Self.favoriteModelKey(configId: option.modelConfigId, model: option.model))
    }

    public func toggleFavoriteModel(_ option: ModelOptionItem) {
        let key = Self.favoriteModelKey(configId: option.modelConfigId, model: option.model)
        if let idx = favoriteModelKeys.firstIndex(of: key) {
            favoriteModelKeys.remove(at: idx)
            HCHaptics.light()
        } else {
            favoriteModelKeys.insert(key, at: 0)
            HCHaptics.medium()
        }
        userDefaults.set(favoriteModelKeys, forKey: Self.favoriteModelsDefaultsKey)
    }

    /// Handle incoming `happyclaw://pair?server=...&code=...` URLs from Camera, Safari, or Messages.
    /// Never connects silently: always raises a Persona-style `HCPairConfirmation` prompt first.
    public func handleIncomingURL(_ url: URL) {
        guard let link = HCPairingLink.parse(url) else { return }
        presentPairingLink(link)
    }

    public func presentPairingLink(_ link: HCPairingLink) {
        var knownURLs = savedServerBookmarks.map(\.serverURL)
        if !serverURLString.isEmpty {
            knownURLs.append(serverURLString)
        }
        pendingPairConfirmation = HCPairConfirmation(link: link, existingServerURLs: knownURLs)
    }

    /// Redeem a user-confirmed one-time QR pairing code for a signed Bearer session.
    public func redeemPairingLink(_ link: HCPairingLink) async {
        pendingPairConfirmation = nil
        authError = nil
        let normalized = normalizeServerURL(link.serverURL.absoluteString)
        guard let url = URL(string: normalized) else {
            authError = HappyClawAPIError.invalidBaseURL.errorDescription
            showToast("配对失败：服务器地址无效")
            return
        }

        serverURLString = normalized
        connectionState = .authenticating
        let client = HappyClawAPIClient(baseURL: url, session: urlSession)
        apiClient = client

        let deviceName: String = {
            #if os(iOS)
            return "HappyClaw iOS"
            #elseif os(macOS)
            return "HappyClaw macOS"
            #else
            return "HappyClaw Apple"
            #endif
        }()

        do {
            let (user, token) = try await client.redeemPairingCode(code: link.code, deviceName: deviceName)
            try? keychain.save(
                ServerCredentials(serverURL: normalized, username: user.username, sessionToken: token),
                synchronizable: iCloudKeychainEnabled
            )
            recordServerBookmark(serverURL: normalized, username: user.username)
            currentUser = user
            mfaChallenge = nil
            connectionState = .connected(demo: false)
            HCHaptics.success()
            showToast("已配对 \(link.hostDisplay)")
            await bootstrapConnectedState(baseURL: url, token: token)
        } catch {
            connectionState = .signedOut
            authError = error.localizedDescription
            showToast("配对失败：\(error.localizedDescription)")
        }
    }

    public func openPlatformDestination(_ destination: PlatformDestination) {
        selectedTab = .platform
        selectedPlatformDestination = destination
        if platformPath.last != destination {
            platformPath.append(destination)
        }
    }

    // MARK: - Auth Lifecycle

    public func restoreSavedSession() {
        Task {
            await restoreSavedSessionNow()
        }
    }

    public func restoreSavedSessionNow() async {
        guard let creds = keychain.load(), let url = URL(string: creds.serverURL) else { return }
        serverURLString = creds.serverURL
        authError = nil
        let client = HappyClawAPIClient(baseURL: url, sessionToken: creds.sessionToken, session: urlSession)
        apiClient = client

        // Stale-While-Revalidate cold-start hydration (modeled after Persona StateCache):
        // paint last known workspaces, sessions, agents, and automations immediately with zero blank screen.
        hydrateFromDiskCache()
        if !workspaces.isEmpty {
            connectionState = .connected(demo: false)
        } else {
            connectionState = .authenticating
        }

        do {
            let me = try await client.me()
            currentUser = me.user
            connectionState = .connected(demo: false)
            await bootstrapConnectedState(baseURL: url, token: creds.sessionToken)
        } catch HappyClawAPIError.unauthorized {
            keychain.clear()
            HCStateCache.clearAll(in: stateCacheDirectory)
            apiClient = nil
            connectionState = .signedOut
            authError = "上次登录会话已过期，请重新登录。"
        } catch {
            if workspaces.isEmpty {
                apiClient = nil
                connectionState = .signedOut
                authError = error.localizedDescription
            } else {
                // Keep cached UI browsable offline and surface a non-destructive reconnect banner.
                chatError = "暂时无法连接服务器（\(error.localizedDescription)），当前显示本地缓存。"
            }
        }
    }

    public func signIn(serverURL rawURL: String, username: String, password: String) async {
        authError = nil
        let normalized = normalizeServerURL(rawURL)
        guard let url = URL(string: normalized), url.scheme == "http" || url.scheme == "https", url.host != nil else {
            authError = HappyClawAPIError.invalidBaseURL.errorDescription
            return
        }

        serverURLString = normalized
        connectionState = .authenticating
        let client = HappyClawAPIClient(baseURL: url, session: urlSession)
        apiClient = client

        do {
            let outcome = try await client.login(username: username.trimmingCharacters(in: .whitespaces), password: password)
            switch outcome {
            case let .mfaRequired(challenge):
                mfaChallenge = challenge
                connectionState = .signedOut
            case let .authenticated(user, token):
                try? keychain.save(
                    ServerCredentials(serverURL: normalized, username: user.username, sessionToken: token),
                    synchronizable: iCloudKeychainEnabled
                )
                recordServerBookmark(serverURL: normalized, username: user.username)
                currentUser = user
                mfaChallenge = nil
                connectionState = .connected(demo: false)
                await bootstrapConnectedState(baseURL: url, token: token)
            }
        } catch {
            connectionState = .signedOut
            authError = error.localizedDescription
        }
    }

    public func submitTwoFactor(code: String) async {
        guard let challenge = mfaChallenge, let client = apiClient, let url = URL(string: serverURLString) else { return }
        authError = nil
        connectionState = .authenticating
        do {
            let (user, token) = try await client.verifyTwoFactor(challenge: challenge, code: code.trimmingCharacters(in: .whitespaces))
            try? keychain.save(
                ServerCredentials(serverURL: serverURLString, username: user.username, sessionToken: token),
                synchronizable: iCloudKeychainEnabled
            )
            recordServerBookmark(serverURL: serverURLString, username: user.username)
            currentUser = user
            mfaChallenge = nil
            connectionState = .connected(demo: false)
            await bootstrapConnectedState(baseURL: url, token: token)
        } catch {
            connectionState = .signedOut
            authError = error.localizedDescription
        }
    }

    public func signOut() async {
        let wasDemo = isDemoMode
        wsListenerTask?.cancel()
        wsListenerTask = nil
        if let ws = wsClient {
            await ws.disconnect()
        }
        wsClient = nil

        if !wasDemo, let client = apiClient {
            try? await client.logout()
        }
        if !wasDemo {
            keychain.clear()
            HCStateCache.clearAll(in: stateCacheDirectory)
        }
        backgroundWarmupTask?.cancel()
        backgroundWarmupTask = nil
        for (_, task) in socketSyncTasks {
            task.cancel()
        }
        socketSyncTasks.removeAll()
        streamFlushTask?.cancel()
        streamFlushTask = nil
        pendingStreamDeltas = [:]
        refreshCoalescer.resetAll()
        loadedPlatformCounts = []
        loadedMemoryWorkspaceJid = nil
        lastAppActiveRefreshAt = nil
        apiClient = nil
        currentUser = nil
        mfaChallenge = nil
        authError = nil
        chatError = nil
        workspaces = []
        sessionsByWorkspace = [:]
        expandedWorkspaces = []
        messagesBySessionKey = [:]
        hasMoreMessagesBySessionKey = [:]
        isLoadingOlderMessages = false
        reducerBySessionKey = [:]
        contextUsageBySessionKey = [:]
        filesByWorkspace = [:]
        modelOptionsByWorkspace = [:]
        modelSelectionBySessionKey = [:]
        modelSummaryBySessionKey = [:]
        modelSelectionRequestGenBySessionKey = [:]
        replyingToMessageBySessionKey = [:]
        syntheticReplyIdBySessionKey = [:]
        unmatchedAssistantMessageIdBySessionKey = [:]
        selectedWorkspaceJid = nil
        selectedSessionId = nil
        isSwitchingSessionDraft = true
        composerText = ""
        isSwitchingSessionDraft = false
        composerAttachments = []
        isCreatingSession = false
        isUploadingFile = false
        isLoadingModelSelection = false
        modelSelectionError = nil
        inspectorPresented = false
        agentProfiles = []
        automations = []
        automationRunsById = [:]
        workItems = []
        memoryItems = []
        skills = []
        mcpServers = []
        plugins = []
        channelAccounts = []
        usageSummary = nil
        billingBalance = nil
        monitorStatus = nil
        selectedWorkspaceJid = nil
        selectedSessionId = nil
        platformPath = []
        wsConnected = false
        connectionState = .signedOut
    }

    func hydrateFromDiskCache() {
        if let cachedWorkspaces = HCStateCache.load("workspaces", as: [WorkspaceGroup].self, in: stateCacheDirectory),
           !cachedWorkspaces.isEmpty {
            workspaces = cachedWorkspaces
        }
        if let cachedSessions = HCStateCache.load("sessions_by_workspace", as: [String: [SessionInfo]].self, in: stateCacheDirectory) {
            sessionsByWorkspace = cachedSessions
        }
        if let cachedAgents = HCStateCache.load("agent_profiles", as: [AgentProfile].self, in: stateCacheDirectory) {
            agentProfiles = cachedAgents
        }
        if let cachedAutomations = HCStateCache.load("automations", as: [AutomationItem].self, in: stateCacheDirectory) {
            automations = cachedAutomations
        }
        if let cachedWorkItems = HCStateCache.load("work_items", as: [WorkItem].self, in: stateCacheDirectory) {
            workItems = cachedWorkItems
        }
        if selectedWorkspaceJid == nil {
            let savedWs = userDefaults.string(forKey: Self.lastWorkspaceDefaultsKey)
            let savedSid = userDefaults.string(forKey: Self.lastSessionDefaultsKey)
            if let savedWs, workspaces.contains(where: { $0.jid == savedWs }) {
                selectedWorkspaceJid = savedWs
                expandedWorkspaces.insert(savedWs)
                if let savedSid, sessionsByWorkspace[savedWs]?.contains(where: { $0.id == savedSid }) == true {
                    selectedSessionId = savedSid
                }
            }
        }
    }

    func bootstrapConnectedState(baseURL: URL, token: String) async {
        // 1. Open WebSocket immediately — never wait behind REST fan-out.
        if enableWebSocket {
            startWebSocket(baseURL: baseURL, token: token)
        }
        // 2. Load ONLY the critical first-paint path (workspaces + priority workspace + active chat).
        // Secondary tabs (Agents, Automations, Capabilities, Observability) lazy-load on demand
        // with SWR disk cache + coalesced refresh to eliminate the 29-request startup storm.
        await refreshWorkspaces()
        // 3. Probe optional server-side ASR status asynchronously without blocking first paint.
        Task { [weak self] in
            await self?.refreshServerAudioTranscribeStatus()
        }
    }

}
