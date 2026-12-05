import Foundation
import HappyClawKit
import Observation
import SwiftUI

protocol CredentialStoring: Sendable {
    func save(_ credentials: ServerCredentials) throws
    func load() -> ServerCredentials?
    func clear()
}

extension KeychainStore: CredentialStoring {}

@MainActor
@Observable
final class AppStore {
    enum ConnectionState: Equatable {
        case signedOut
        case authenticating
        case connected(demo: Bool)
    }

    private enum PreferenceKey {
        static let accentTheme = "happyclaw.preference.accentTheme"
        static let colorScheme = "happyclaw.preference.colorScheme"
    }

    // MARK: - Persistent Preferences

    private var storedAccentTheme: HappyClawAccentTheme = .teal
    private var storedColorSchemePreference: HappyClawColorSchemePreference = .system

    var accentTheme: HappyClawAccentTheme {
        get { storedAccentTheme }
        set {
            storedAccentTheme = newValue
            userDefaults.set(newValue.rawValue, forKey: PreferenceKey.accentTheme)
        }
    }

    var colorSchemePreference: HappyClawColorSchemePreference {
        get { storedColorSchemePreference }
        set {
            storedColorSchemePreference = newValue
            userDefaults.set(newValue.rawValue, forKey: PreferenceKey.colorScheme)
        }
    }

    // MARK: - Auth & Connection

    var connectionState: ConnectionState = .signedOut
    var serverURLString: String = ""
    var currentUser: UserPublic?
    var mfaChallenge: String?
    var authError: String?
    var wsConnected: Bool = false

    // MARK: - Navigation & Workspace Data

    var workspaces: [WorkspaceGroup] = []
    var sessionsByWorkspace: [String: [SessionInfo]] = [:]
    var expandedWorkspaces: Set<String> = []
    var selectedWorkspaceJid: String?
    var selectedSessionId: String?

    // MARK: - Active Chat State

    var messagesBySessionKey: [String: [ChatMessage]] = [:]
    var reducerBySessionKey: [String: StreamTurnReducer] = [:]
    var contextUsageBySessionKey: [String: ContextUsage] = [:]
    var filesByWorkspace: [String: [WorkspaceFileEntry]] = [:]
    var modelSummaryBySessionKey: [String: SessionModelSummary] = [:]
    var composerText: String = ""
    var composerFollowUpMode: FollowUpMode = .queue
    var isSending: Bool = false
    var chatError: String?
    var inspectorPresented: Bool = false
    var showSettings: Bool = false

    private let keychain: any CredentialStoring
    private let userDefaults: UserDefaults
    private let urlSession: URLSession
    private let enableWebSocket: Bool
    private var apiClient: HappyClawAPIClient?
    private var wsClient: HappyClawWebSocketClient?
    private var wsListenerTask: Task<Void, Never>?
    @ObservationIgnored private var syntheticReplyIdBySessionKey: [String: String] = [:]
    @ObservationIgnored private var unmatchedAssistantMessageIdBySessionKey: [String: String] = [:]

    init(
        keychain: any CredentialStoring = KeychainStore(),
        userDefaults: UserDefaults = .standard,
        urlSession: URLSession = .shared,
        autoRestore: Bool = true,
        enableWebSocket: Bool = true
    ) {
        self.keychain = keychain
        self.userDefaults = userDefaults
        self.urlSession = urlSession
        self.enableWebSocket = enableWebSocket

        if let rawTheme = userDefaults.string(forKey: PreferenceKey.accentTheme),
           let savedTheme = HappyClawAccentTheme(rawValue: rawTheme) {
            storedAccentTheme = savedTheme
        }
        if let rawScheme = userDefaults.string(forKey: PreferenceKey.colorScheme),
           let savedScheme = HappyClawColorSchemePreference(rawValue: rawScheme) {
            storedColorSchemePreference = savedScheme
        }

        if ProcessInfo.processInfo.arguments.contains("--demo") {
            enterDemoMode()
        } else if autoRestore {
            restoreSavedSession()
        }
    }

    // MARK: - Derived Properties

    var isDemoMode: Bool {
        if case .connected(demo: true) = connectionState { return true }
        return false
    }

    var selectedWorkspace: WorkspaceGroup? {
        workspaces.first { $0.jid == selectedWorkspaceJid }
    }

    var selectedSession: SessionInfo? {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return nil }
        return sessionsByWorkspace[wsJid]?.first { $0.id == sid }
    }

    var activeSessionKey: String? {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return nil }
        return SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
    }

    var activeMessages: [ChatMessage] {
        guard let key = activeSessionKey else { return [] }
        return messagesBySessionKey[key] ?? []
    }

    var activeReducer: StreamTurnReducer {
        guard let key = activeSessionKey else { return StreamTurnReducer() }
        return reducerBySessionKey[key] ?? StreamTurnReducer()
    }

    var activeContextUsage: ContextUsage? {
        guard let key = activeSessionKey else { return nil }
        return contextUsageBySessionKey[key]
    }

    var activeModelSummary: SessionModelSummary {
        guard let key = activeSessionKey else {
            return SessionModelSummary(connectionName: "默认连接", model: "claude-opus-5-5", effort: "high")
        }
        return modelSummaryBySessionKey[key]
            ?? SessionModelSummary(connectionName: "默认连接", model: "claude-opus-5-5", effort: "high")
    }

    var activeFiles: [WorkspaceFileEntry] {
        guard let wsJid = selectedWorkspaceJid else { return [] }
        return filesByWorkspace[wsJid] ?? []
    }

    // MARK: - Session Lifecycle

    func restoreSavedSession() {
        Task {
            await restoreSavedSessionNow()
        }
    }

    func restoreSavedSessionNow() async {
        guard let creds = keychain.load(), let url = URL(string: creds.serverURL) else {
            return
        }
        serverURLString = creds.serverURL
        authError = nil
        let client = HappyClawAPIClient(baseURL: url, sessionToken: creds.sessionToken, session: urlSession)
        apiClient = client
        connectionState = .authenticating

        do {
            let me = try await client.me()
            guard apiClient === client, connectionState == .authenticating else { return }
            currentUser = me.user
            connectionState = .connected(demo: false)
            await bootstrapConnectedState(baseURL: url, token: creds.sessionToken)
        } catch let error as HappyClawAPIError where isUnauthorized(error) {
            guard apiClient === client, connectionState == .authenticating else { return }
            keychain.clear()
            apiClient = nil
            connectionState = .signedOut
            authError = "上次登录会话已过期，请重新登录。"
        } catch {
            guard apiClient === client, connectionState == .authenticating else { return }
            apiClient = nil
            connectionState = .signedOut
            authError = "无法连接服务器（\(error.localizedDescription)），请检查网络后重试。"
        }
    }

    private func isUnauthorized(_ error: HappyClawAPIError) -> Bool {
        if case .unauthorized = error { return true }
        return false
    }

    func signIn(serverURL rawURL: String, username: String, password: String) async {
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
                try? keychain.save(ServerCredentials(serverURL: normalized, username: user.username, sessionToken: token))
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

    func submitTwoFactor(code: String) async {
        guard let challenge = mfaChallenge, let client = apiClient, let url = URL(string: serverURLString) else {
            return
        }
        authError = nil
        connectionState = .authenticating
        do {
            let (user, token) = try await client.verifyTwoFactor(challenge: challenge, code: code.trimmingCharacters(in: .whitespaces))
            try? keychain.save(ServerCredentials(serverURL: serverURLString, username: user.username, sessionToken: token))
            currentUser = user
            mfaChallenge = nil
            connectionState = .connected(demo: false)
            await bootstrapConnectedState(baseURL: url, token: token)
        } catch {
            connectionState = .signedOut
            authError = error.localizedDescription
        }
    }

    func signOut() async {
        let wasDemo = isDemoMode
        wsListenerTask?.cancel()
        wsListenerTask = nil
        if let ws = wsClient {
            await ws.disconnect()
        }
        wsClient = nil

        if !wasDemo {
            if let client = apiClient {
                try? await client.logout()
            }
            keychain.clear()
        }
        apiClient = nil
        currentUser = nil
        mfaChallenge = nil
        authError = nil
        workspaces = []
        sessionsByWorkspace = [:]
        expandedWorkspaces = []
        messagesBySessionKey = [:]
        reducerBySessionKey = [:]
        contextUsageBySessionKey = [:]
        filesByWorkspace = [:]
        modelSummaryBySessionKey = [:]
        syntheticReplyIdBySessionKey = [:]
        unmatchedAssistantMessageIdBySessionKey = [:]
        selectedWorkspaceJid = nil
        selectedSessionId = nil
        composerText = ""
        chatError = nil
        wsConnected = false
        inspectorPresented = false
        showSettings = false
        connectionState = .signedOut
    }

    // MARK: - Live Data Loading

    private func bootstrapConnectedState(baseURL: URL, token: String) async {
        await refreshWorkspaces()
        if enableWebSocket {
            startWebSocket(baseURL: baseURL, token: token)
        }
    }

    func refreshWorkspaces() async {
        guard !isDemoMode, let client = apiClient else { return }
        do {
            let list = try await client.fetchWorkspaces()
            workspaces = list
            if expandedWorkspaces.isEmpty, let first = list.first {
                expandedWorkspaces.insert(first.jid)
            }
            for ws in list.prefix(6) {
                await refreshSessions(workspaceJid: ws.jid)
            }
            if selectedWorkspaceJid == nil, let first = list.first {
                selectedWorkspaceJid = first.jid
                if let firstSession = sessionsByWorkspace[first.jid]?.first {
                    await selectSession(workspaceJid: first.jid, sessionId: firstSession.id)
                }
            }
        } catch {
            chatError = error.localizedDescription
        }
    }

    func refreshSessions(workspaceJid: String) async {
        guard !isDemoMode, let client = apiClient else { return }
        do {
            let sessions = try await client.fetchSessions(workspaceJid: workspaceJid)
            sessionsByWorkspace[workspaceJid] = sessions
        } catch {
            chatError = error.localizedDescription
        }
    }

    func selectSession(workspaceJid: String, sessionId: String) async {
        selectedWorkspaceJid = workspaceJid
        selectedSessionId = sessionId
        expandedWorkspaces.insert(workspaceJid)
        chatError = nil

        guard !isDemoMode, let client = apiClient else { return }
        let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
        async let msgsTask = client.fetchMessages(workspaceJid: workspaceJid, sessionId: sessionId)
        async let ctxTask = try? client.fetchContextUsage(workspaceJid: workspaceJid, sessionId: sessionId)
        async let filesTask = try? client.fetchFiles(workspaceJid: workspaceJid, sessionId: sessionId)

        do {
            messagesBySessionKey[key] = try await msgsTask
            syntheticReplyIdBySessionKey[key] = nil
            unmatchedAssistantMessageIdBySessionKey[key] = nil
        } catch {
            if selectedWorkspaceJid == workspaceJid && selectedSessionId == sessionId {
                chatError = error.localizedDescription
            }
        }
        if let usage = await ctxTask {
            contextUsageBySessionKey[key] = usage
        }
        if let files = await filesTask {
            filesByWorkspace[workspaceJid] = files
        }
    }

    func createSession(in workspaceJid: String) async {
        if isDemoMode {
            let id = "demo-\(UUID().uuidString.prefix(6).lowercased())"
            let now = ISO8601DateFormatter().string(from: Date())
            let newSession = SessionInfo(
                id: id,
                name: "新会话",
                status: "idle",
                createdAt: now,
                lastActiveAt: now,
                lastMessagePreview: "等待输入…"
            )
            var list = sessionsByWorkspace[workspaceJid] ?? []
            list.insert(newSession, at: 0)
            sessionsByWorkspace[workspaceJid] = SessionOrdering.sort(list)
            selectedWorkspaceJid = workspaceJid
            selectedSessionId = id
            return
        }

        guard let client = apiClient else { return }
        do {
            let session = try await client.createSession(workspaceJid: workspaceJid)
            await refreshSessions(workspaceJid: workspaceJid)
            await selectSession(workspaceJid: workspaceJid, sessionId: session.id)
        } catch {
            chatError = error.localizedDescription
        }
    }

    func sendCurrentDraft(overrideText: String? = nil, mode: FollowUpMode? = nil) async {
        let text = (overrideText ?? composerText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return }

        if overrideText == nil {
            composerText = ""
        }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)

        if isDemoMode {
            await simulateDemoReply(sessionKey: key, prompt: text)
            return
        }

        guard let client = apiClient else { return }
        isSending = true
        chatError = nil
        defer { isSending = false }

        do {
            let response = try await client.sendMessage(
                workspaceJid: wsJid,
                sessionId: sid,
                content: text,
                followUpBehavior: mode ?? composerFollowUpMode
            )
            if response.cleared == true {
                messagesBySessionKey[key] = []
                reducerBySessionKey[key]?.reset()
                syntheticReplyIdBySessionKey[key] = nil
                unmatchedAssistantMessageIdBySessionKey[key] = nil
                return
            }
            let optimistic = ChatMessage(
                id: response.messageId ?? UUID().uuidString,
                chatJid: key,
                sender: currentUser?.id ?? "me",
                senderName: currentUser?.displayName ?? currentUser?.username ?? "我",
                content: text,
                timestamp: response.timestamp ?? ISO8601DateFormatter().string(from: Date()),
                isFromMe: false
            )
            appendMessageIfNeeded(optimistic, to: key)
            if response.disposition == "started" {
                var reducer = reducerBySessionKey[key] ?? StreamTurnReducer()
                reducer.reset()
                reducer.start()
                reducerBySessionKey[key] = reducer
            }
        } catch {
            if overrideText == nil && composerText.isEmpty {
                composerText = text
            }
            chatError = error.localizedDescription
        }
    }

    func stopActiveSession() async {
        guard let wsJid = selectedWorkspaceJid, let sid = selectedSessionId else { return }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        if isDemoMode {
            reducerBySessionKey[key]?.finish()
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.stopSession(workspaceJid: wsJid, sessionId: sid)
            reducerBySessionKey[key]?.finish()
        } catch {
            chatError = error.localizedDescription
        }
    }

    // MARK: - WebSocket Handling

    private func startWebSocket(baseURL: URL, token: String) {
        wsListenerTask?.cancel()
        let ws = HappyClawWebSocketClient(baseURL: baseURL, sessionToken: token, session: urlSession)
        wsClient = ws

        wsListenerTask = Task {
            let stream = await ws.events()
            for await event in stream {
                handleSocketEvent(event)
            }
        }
    }

    func handleSocketEvent(_ event: HappyClawSocketEvent) {
        switch event {
        case .connected:
            wsConnected = true
        case .disconnected:
            wsConnected = false
        case let .newMessage(chatJid, message):
            reconcileIncomingMessage(message, for: chatJid)
        case let .streamEvent(chatJid, payload):
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.apply(payload)
            reducerBySessionKey[chatJid] = reducer
        case let .runStarted(chatJid, _):
            syntheticReplyIdBySessionKey[chatJid] = nil
            unmatchedAssistantMessageIdBySessionKey[chatJid] = nil
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.reset()
            reducer.start()
            reducerBySessionKey[chatJid] = reducer
        case let .agentReply(chatJid, text, runId):
            var reducer = reducerBySessionKey[chatJid] ?? StreamTurnReducer()
            reducer.finish()
            let finalText = text.isEmpty ? reducer.partialText : text
            let steps = reducer.steps.isEmpty ? nil : reducer.steps
            if !finalText.isEmpty || steps != nil {
                reconcileAgentReply(
                    chatJid: chatJid,
                    text: finalText,
                    runId: runId,
                    steps: steps
                )
            }
            reducer.reset()
            reducerBySessionKey[chatJid] = reducer
        case let .runFinished(chatJid, _):
            reducerBySessionKey[chatJid]?.finish()
        case let .agentError(chatJid, message):
            reducerBySessionKey[chatJid]?.finish()
            if chatJid == activeSessionKey {
                chatError = message
            }
        }
    }

    private func reconcileIncomingMessage(_ message: ChatMessage, for key: String) {
        var list = messagesBySessionKey[key] ?? []

        if let existingIndex = list.firstIndex(where: { $0.id == message.id }) {
            list[existingIndex] = mergeMessage(incoming: message, existing: list[existingIndex])
            messagesBySessionKey[key] = list
            return
        }

        if message.isFromMe {
            if let syntheticId = syntheticReplyIdBySessionKey[key],
               let syntheticIndex = list.lastIndex(where: { $0.id == syntheticId }),
               messagesRepresentSameAssistantReply(list[syntheticIndex], message) {
                list[syntheticIndex] = mergeMessage(incoming: message, existing: list[syntheticIndex])
                messagesBySessionKey[key] = list
                syntheticReplyIdBySessionKey[key] = nil
                return
            }

            list.append(message)
            messagesBySessionKey[key] = list
            unmatchedAssistantMessageIdBySessionKey[key] = message.id
            return
        }

        syntheticReplyIdBySessionKey[key] = nil
        unmatchedAssistantMessageIdBySessionKey[key] = nil
        list.append(message)
        messagesBySessionKey[key] = list
    }

    private func reconcileAgentReply(
        chatJid key: String,
        text: String,
        runId: String?,
        steps: [StreamingStep]?
    ) {
        var list = messagesBySessionKey[key] ?? []
        let syntheticId = runId.flatMap { $0.isEmpty ? nil : "reply-\($0)" } ?? "reply-\(UUID().uuidString)"
        let synthetic = ChatMessage(
            id: syntheticId,
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: text,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            isFromMe: true,
            turnId: runId,
            steps: steps
        )

        if let unmatchedId = unmatchedAssistantMessageIdBySessionKey[key],
           let existingIndex = list.lastIndex(where: { $0.id == unmatchedId }),
           messagesRepresentSameAssistantReply(list[existingIndex], synthetic) {
            list[existingIndex] = mergeMessage(incoming: list[existingIndex], existing: synthetic)
            messagesBySessionKey[key] = list
            unmatchedAssistantMessageIdBySessionKey[key] = nil
            return
        }

        if let existingIndex = list.firstIndex(where: { $0.id == synthetic.id }) {
            list[existingIndex] = mergeMessage(incoming: synthetic, existing: list[existingIndex])
            messagesBySessionKey[key] = list
            syntheticReplyIdBySessionKey[key] = synthetic.id
            return
        }

        list.append(synthetic)
        messagesBySessionKey[key] = list
        syntheticReplyIdBySessionKey[key] = synthetic.id
    }

    private func messagesRepresentSameAssistantReply(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
        if let lhsTurn = lhs.turnId, !lhsTurn.isEmpty, lhsTurn == rhs.turnId {
            return true
        }
        let lhsText = lhs.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsText = rhs.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return !lhsText.isEmpty && lhsText == rhsText
    }

    private func mergeMessage(incoming: ChatMessage, existing: ChatMessage) -> ChatMessage {
        let resolvedSteps: [StreamingStep]?
        if let incomingSteps = incoming.steps, !incomingSteps.isEmpty {
            resolvedSteps = incomingSteps
        } else {
            resolvedSteps = existing.steps
        }
        return ChatMessage(
            id: incoming.id,
            chatJid: incoming.chatJid,
            sender: incoming.sender,
            senderName: incoming.senderName,
            content: incoming.content.isEmpty ? existing.content : incoming.content,
            timestamp: incoming.timestamp,
            isFromMe: incoming.isFromMe,
            turnId: incoming.turnId ?? existing.turnId,
            hasTrace: incoming.hasTrace ?? existing.hasTrace,
            deliveryStatus: incoming.deliveryStatus ?? existing.deliveryStatus,
            deliveryMode: incoming.deliveryMode ?? existing.deliveryMode,
            sourceKind: incoming.sourceKind ?? existing.sourceKind,
            steps: resolvedSteps
        )
    }

    private func appendMessageIfNeeded(_ message: ChatMessage, to key: String) {
        if !message.isFromMe {
            syntheticReplyIdBySessionKey[key] = nil
            unmatchedAssistantMessageIdBySessionKey[key] = nil
        }
        var list = messagesBySessionKey[key] ?? []
        if !list.contains(where: { $0.id == message.id }) {
            list.append(message)
            messagesBySessionKey[key] = list
        }
    }

    private func normalizeServerURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return trimmed
        }
        return "https://\(trimmed)"
    }

    // MARK: - Demo Mode (for instant UI & iPhone Duo verification)

    func enterDemoMode() {
        apiClient = nil
        authError = nil
        chatError = nil
        mfaChallenge = nil
        syntheticReplyIdBySessionKey = [:]
        unmatchedAssistantMessageIdBySessionKey = [:]
        currentUser = UserPublic(
            id: "demo-owner",
            username: "owner",
            displayName: "Demo Owner",
            role: "admin",
            avatarEmoji: "🧭"
        )
        serverURLString = "https://happyclaw.example.com"
        wsConnected = true
        connectionState = .connected(demo: true)

        let homeWs = WorkspaceGroup(
            jid: "web:home",
            name: "Home",
            folder: "main",
            interactionMode: "assistant",
            workMode: "multi",
            kind: "home",
            isHome: true,
            isMyHome: true,
            executionMode: "host",
            agentProfileName: "HappyClaw",
            agentProfileAvatarEmoji: "⚡️",
            lastMessageTime: "2026-12-05T09:15:00Z"
        )
        let iosWs = WorkspaceGroup(
            jid: "web:ios-app",
            name: "happyclaw-ios",
            folder: "happyclaw-ios",
            interactionMode: "assistant",
            workMode: "multi",
            kind: "web",
            executionMode: "host",
            agentProfileName: "Swift Architect",
            agentProfileAvatarEmoji: "🧊",
            lastMessageTime: "2026-12-05T09:20:00Z"
        )

        workspaces = [homeWs, iosWs]
        expandedWorkspaces = [homeWs.jid, iosWs.jid]

        let s1 = SessionInfo(
            id: "sess-liquid",
            name: "Liquid Glass & iPhone Duo 适配",
            status: "idle",
            createdAt: "2026-12-05T08:30:00Z",
            lastActiveAt: "2026-12-05T09:20:00Z",
            pinnedAt: "2026-12-05T08:35:00Z",
            lastMessagePreview: "已完成 NavigationSplitView + GlassEffectContainer 布局"
        )
        let s2 = SessionInfo(
            id: "sess-tf",
            name: "TestFlight 自动发版流水线",
            status: "running",
            createdAt: "2026-12-05T08:00:00Z",
            lastActiveAt: "2026-12-05T09:12:00Z",
            lastMessagePreview: "正在校验 Xcode 27.2 SDK 与 ASC API 自动签名"
        )
        let s3 = SessionInfo(
            id: "sess-ops",
            name: "每日状态巡检",
            status: "idle",
            createdAt: "2026-12-04T22:00:00Z",
            lastActiveAt: "2026-12-05T07:00:00Z",
            lastMessagePreview: "3 个工作区健康，无积压队列"
        )

        sessionsByWorkspace = [
            iosWs.jid: SessionOrdering.sort([s1, s2]),
            homeWs.jid: [s3],
        ]

        selectedWorkspaceJid = iosWs.jid
        selectedSessionId = s1.id

        let key1 = SessionAddress.runtimeJid(workspaceJid: iosWs.jid, sessionId: s1.id)
        messagesBySessionKey[key1] = [
            ChatMessage(
                id: "m1",
                chatJid: key1,
                sender: "demo-owner",
                senderName: "Demo Owner",
                content: "帮我检查 iPhone Duo 展开态和 Liquid Glass 的分层是否符合 iOS 27.1 规范，顺便确认 Bearer 鉴权和 TestFlight 流水线。",
                timestamp: "2026-12-05T09:18:00Z",
                isFromMe: false
            ),
            ChatMessage(
                id: "m2",
                chatJid: key1,
                sender: "assistant",
                senderName: "HappyClaw",
                content: """
                已完成原生客户端架构与三项核心核对：

                1. **Liquid Glass 分层**：仅对悬浮控制层（底部 `GlassEffectContainer` Composer、工具栏、模型胶囊）使用 `.glassEffect()`，对话正文与代码块保持干净实底，避免玻璃叠玻璃导致对比度下降。
                2. **iPhone Duo 自适应**：闭合外屏（`compact`）保持单栏高效切换并精简侧边系统栏；展开 7.6 英寸内屏（`regular × regular`）自动切换为 `NavigationSplitView` + 右侧 `.inspector` 文件与轨迹面板。
                3. **GitHub Release → TestFlight**：采用 `runs-on: xcode-27` + 纯 App Store Connect API Key 自动签名，无需维护 `.p12` 与 Provisioning Profile。

                ```swift
                GlassEffectContainer(spacing: 10) {
                    ComposerBar()
                        .glassEffect(.regular.interactive(), in: Capsule())
                }
                ```
                """,
                timestamp: "2026-12-05T09:19:12Z",
                isFromMe: true,
                steps: [
                    StreamingStep(
                        id: "st-think-1",
                        kind: .thinking,
                        status: .done,
                        text: "检查 iOS 27.1 SDK 侧边垂直导航栏行为，以及 HappyClaw Bearer session 鉴权与 WebSocket upgrade 兼容性。",
                        title: "核对 iOS 27.1 Duo 布局与 Bearer 鉴权",
                        durationMs: 1240
                    ),
                    StreamingStep(
                        id: "st-tool-1",
                        kind: .tool,
                        status: .done,
                        toolUseId: "t1",
                        toolName: "Read",
                        summary: "src/middleware/auth.ts · src/web.ts",
                        resultPreview: "verifySessionFromHeaders 支持 Cookie 优先 + Bearer 签名校验"
                    ),
                    StreamingStep(
                        id: "st-tool-2",
                        kind: .tool,
                        status: .done,
                        toolUseId: "t2",
                        toolName: "AskUserQuestion",
                        summary: "确认下一步推送通道方案",
                        questions: [
                            StepQuestion(
                                question: "下一步 APNs 推送通知希望先接哪种方式？",
                                options: [
                                    "开源无状态 Push Relay（推荐）",
                                    "仅自编译直连 APNs .p8",
                                ],
                                descriptions: [
                                    "支持标准 TestFlight 安装包直接收通知与灵动岛更新",
                                    "零中继，适合只给个人自签分发",
                                ]
                            ),
                        ]
                    ),
                ]
            ),
        ]

        contextUsageBySessionKey[key1] = ContextUsage(usedTokens: 42_800, contextWindow: 200_000, percentage: 21.4)
        modelSummaryBySessionKey[key1] = SessionModelSummary(connectionName: "Primary", model: "claude-opus-5-5", effort: "high")

        filesByWorkspace[iosWs.jid] = [
            WorkspaceFileEntry(name: "project.yml", path: "project.yml", type: "file", size: 1840),
            WorkspaceFileEntry(name: "Packages/HappyClawKit", path: "Packages/HappyClawKit", type: "directory"),
            WorkspaceFileEntry(name: "App/Sources/Views/RootView.swift", path: "App/Sources/Views/RootView.swift", type: "file", size: 3290),
            WorkspaceFileEntry(name: "App/Sources/Views/Chat/GlassComposerView.swift", path: "App/Sources/Views/Chat/GlassComposerView.swift", type: "file", size: 4120),
            WorkspaceFileEntry(name: ".github/workflows/ios-testflight.yml", path: ".github/workflows/ios-testflight.yml", type: "file", size: 5180),
        ]
    }

    private func simulateDemoReply(sessionKey: String, prompt: String) async {
        let userMsg = ChatMessage(
            id: "demo-u-\(UUID().uuidString)",
            chatJid: sessionKey,
            sender: "demo-owner",
            senderName: "Demo Owner",
            content: prompt,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            isFromMe: false
        )
        appendMessageIfNeeded(userMsg, to: sessionKey)

        var reducer = StreamTurnReducer()
        reducer.start()
        reducer.apply(StreamEventPayload(eventType: "thinking_start"))
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "分析用户输入并模拟 HappyClaw 流式步骤归并…"))
        reducerBySessionKey[sessionKey] = reducer

        try? await Task.sleep(for: .milliseconds(450))
        reducer.apply(StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 450))
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "demo-t", toolName: "Inspect", toolInputSummary: "检查本地演示上下文"))
        reducerBySessionKey[sessionKey] = reducer

        try? await Task.sleep(for: .milliseconds(350))
        reducer.apply(StreamEventPayload(eventType: "tool_result", toolUseId: "demo-t", toolResultPreview: "OK", isError: false))
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "已收到「\(prompt)」。当前为本地演示模式；退出后输入你的 HappyClaw 服务器地址即可直连真实会话与 WebSocket。"))
        reducer.finish()

        let reply = ChatMessage(
            id: "demo-a-\(UUID().uuidString)",
            chatJid: sessionKey,
            sender: "assistant",
            senderName: "HappyClaw",
            content: reducer.partialText,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            isFromMe: true,
            steps: reducer.steps
        )
        appendMessageIfNeeded(reply, to: sessionKey)
        reducer.reset()
        reducerBySessionKey[sessionKey] = reducer
    }
}
