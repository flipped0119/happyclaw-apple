import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

public struct ImmutableSendCommand: Equatable, Sendable {
    public let accountSessionID: AccountSessionID
    public let identityGeneration: UUID
    public let workspaceJid: String
    public let sessionId: String
    public let explicitText: String

    public var sessionKey: String {
        SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
    }
}

@MainActor
enum SystemRouteTarget {
    static func workspace(_ query: String?, fallback: String?, store: AppStore) -> WorkspaceGroup? {
        let workspaces = store.workspaces
        if let query, !query.isEmpty {
            let ids = workspaces.filter { $0.jid == query }
            let matches = ids.isEmpty ? workspaces.filter { $0.name == query } : ids
            guard matches.count == 1 else {
                store.showToast("找不到唯一工作区「\(query)」，请检查当前服务器与工作区名称")
                return nil
            }
            return matches.first
        }
        let target = workspaces.first { $0.jid == fallback }
            ?? workspaces.first { $0.isMyHome == true || $0.isHome == true }
            ?? workspaces.first
        if target == nil { store.showToast("当前没有可用的工作区") }
        return target
    }

    static func selectFilesWorkspace(_ jid: String, store: AppStore) -> Bool {
        guard shouldClearSession(
            for: jid, selectedWorkspace: store.selectedWorkspaceJid, selectedSession: store.selectedSessionId, store: store
        ) else { return true }
        if store.selectedSessionId == nil, !store.composerText.isEmpty || !store.composerAttachments.isEmpty {
            store.showToast("请先发送或清空当前草稿，再切换工作区文件")
            return false
        }
        store.selectedSessionId = nil
        store.selectedWorkspaceJid = jid
        store.isSwitchingSessionDraft = true
        store.composerText = ""
        store.composerAttachments = []
        store.isSwitchingSessionDraft = false
        return true
    }

    static func shouldClearSession(
        for jid: String, selectedWorkspace: String?, selectedSession: String?, store: AppStore
    ) -> Bool {
        if selectedWorkspace != jid { return true }
        guard let selectedSession, let known = store.sessionsByWorkspace[jid], !known.isEmpty else { return false }
        return !known.contains { $0.id == selectedSession }
    }
}

@MainActor
struct SystemRouteSendCoordinator {
    private let store: AppStore
    private let scene: SceneSession?
    private let lock: AppLockCoordinator
    private let session: AccountSession?
    private let environment: AppEnvironment?
    private let accountID: AccountSessionID
    private let generation: UUID

    init(store: AppStore, scene: SceneSession? = nil, lock: AppLockCoordinator) {
        self.store = store
        self.scene = scene
        self.lock = lock
        session = store.accountSession
        environment = scene?.environment ?? store.appEnvironment
        accountID = store.accountSession?.id ?? AccountSessionID(store.taskScope.id)
        generation = store.ownership.identityGeneration
    }

    private var isBindingStillValid: Bool {
        guard !lock.effectiveIsLocked, case .connected = store.connectionState,
              store.maySubmitOutbox, store.admitsIdentity(generation),
              store.accountSession === session else { return false }
        if let scene, scene.accountSession !== session { return false }
        if let session {
            guard !session.isClosed, session.id == accountID, environment?.currentSession === session else { return false }
        } else if environment != nil || AccountSessionID(store.taskScope.id) != accountID {
            return false
        }
        return true
    }

    private func permitsShortcutText(_ trimmed: String) -> Bool {
        guard trimmed.lowercased() != "/clear" else {
            store.showToast("快捷发送不支持直接执行 /clear，请在对话窗口中确认清空")
            return false
        }
        return true
    }

    func resolveAndSend(
        _ route: HCSystemRoute,
        expectedAccountID: AccountSessionID? = nil,
        expectedIdentityGeneration: UUID? = nil
    ) async -> Bool {
        guard isBindingStillValid,
              expectedAccountID == nil || expectedAccountID == accountID,
              expectedIdentityGeneration == nil || expectedIdentityGeneration == generation else { return false }
        let query: String?
        let prompt: String
        let newSession: Bool
        switch route {
        case let .newTask(workspace, text, create):
            (query, prompt, newSession) = (workspace, text, create)
        case let .ask(text, workspace, create):
            (query, prompt, newSession) = (workspace, text, create)
        default:
            return false
        }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard permitsShortcutText(text) else { return false }
        guard prompt.count <= 32_000, !text.isEmpty else {
            store.showToast("提示词不能为空且不能超过 32000 字符")
            return false
        }
        let initialWorkspace: String?
        let initialSession: String?
        if let scene {
            initialWorkspace = scene.selectedWorkspaceJid
            initialSession = scene.selectedSessionId
        } else {
            initialWorkspace = store.selectedWorkspaceJid
            initialSession = store.selectedSessionId
        }

        // The interactive refresh and creation helpers also select a chat and load or clear its draft.
        if store.workspaces.isEmpty {
            let fetched = try? await store.apiClient?.fetchWorkspaces()
            guard isBindingStillValid else { return false }
            if store.workspaces.isEmpty, let fetched { store.workspaces = fetched }
        }
        guard let ws = SystemRouteTarget.workspace(query, fallback: initialWorkspace, store: store) else { return false }
        let target: SessionInfo?
        if newSession {
            target = try? await store.apiClient?.createSession(workspaceJid: ws.jid)
            guard isBindingStillValid else { return false }
            if let target {
                let key = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: target.id)
                if store.messagesBySessionKey[key] == nil { store.messagesBySessionKey[key] = [] }
                var list = store.sessionsByWorkspace[ws.jid] ?? []
                list.removeAll { $0.id == target.id }
                list.insert(target, at: 0)
                store.sessionsByWorkspace[ws.jid] = SessionOrdering.sort(list)
            }
        } else {
            await store.refreshSessions(workspaceJid: ws.jid)
            guard isBindingStillValid else { return false }
            let list = store.sessionsByWorkspace[ws.jid] ?? []
            target = (initialWorkspace == ws.jid ? list.first { $0.id == initialSession } : nil) ?? list.first
        }
        guard let target else {
            store.showToast("无法打开会话，请先创建会话")
            return false
        }
        return await execute(ImmutableSendCommand(
            accountSessionID: accountID, identityGeneration: generation,
            workspaceJid: ws.jid, sessionId: target.id, explicitText: text
        ))
    }

    func execute(_ command: ImmutableSendCommand) async -> Bool {
        guard isBindingStillValid, command.accountSessionID == accountID,
              command.identityGeneration == generation else { return false }
        let trimmed = command.explicitText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard permitsShortcutText(trimmed) else { return false }
        if store.messagesBySessionKey[command.sessionKey] == nil {
            await SessionMessageCacheCoordinator.hydrateCachedMessagesAsync(for: command.sessionKey, store: store)
            guard isBindingStillValid else { return false }
        }
        let now = store.now()
        let pending = PendingOutgoingMessage(
            id: UUID().uuidString.lowercased(), sessionKey: command.sessionKey,
            content: command.explicitText, attachments: [], mode: .queue,
            timestamp: HCISO8601.plain.string(from: now), createdAt: now, isSending: false,
            quotedReply: nil, draftText: nil, draftUpdatedAt: nil,
            originWindow: scene?.id.rawValue, draftClearedOnPersist: true
        )
        guard isBindingStillValid, !store.sendingSessionKeys.contains(command.sessionKey),
              !store.stagingSessionKeys.contains(command.sessionKey) else { return false }
        let delivered = await ChatOutboxCoordinator.forStore(store).enqueueOutgoing(
            pending, allowAutoRetry: false, admitDelivery: { isBindingStillValid }
        )
        return delivered && isBindingStillValid
    }
}
