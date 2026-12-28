import Foundation
import HappyClawCore
import HappyClawKit

extension DemoHub {
    func handleHTTP(_ request: URLRequest, record: Bool = true) -> (Data, HTTPURLResponse) {
        if record && configuration.recordsRequests {
            lock.withLock {
                state.recordedRequests.append(request)
                if state.recordedRequests.count > 256 { state.recordedRequests.removeFirst() }
            }
        }
        let method = (request.httpMethod ?? "GET").uppercased()
        let url = request.url ?? Self.baseURL
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let rawSegments = (components?.percentEncodedPath ?? "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).removingPercentEncoding ?? String($0) }
        let query = Dictionary(
            (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { _, latest in latest }
        )
        if let result = attachmentRoute(request, method: method, url: url, parts: rawSegments, query: query) { return result }
        let bodyDict = decodeJSONBody(request.httpBody)

        // Dispatch by (method, path segments).
        if rawSegments == ["api", "auth", "status"], method == "GET" {
            return jsonOK(url, ["initialized": true, "hasAdmin": true])
        }
        if rawSegments == ["api", "auth", "me"], method == "GET" {
            return handleAuthMe(url)
        }
        if rawSegments == ["api", "auth", "logout"], method == "POST" {
            return jsonOK(url, ["success": true])
        }
        if rawSegments == ["api", "capabilities"], method == "GET" {
            return jsonOK(url, [
                "protocolVersion": 1,
                "features": Self.demoCapabilitiesMap,
            ])
        }
        if rawSegments == ["api", "audio", "transcribe", "status"], method == "GET" {
            return jsonOK(url, ["configured": true, "model": "demo-whisper"])
        }
        if rawSegments == ["api", "audio", "transcribe"], method == "POST" {
            return jsonOK(url, ["text": "这是一段来自 DemoHub 的语音转写演示文本。", "model": "demo-whisper", "duration_ms": 420])
        }
        if rawSegments == ["api", "push", "apns", "register"] || rawSegments == ["api", "push", "apns", "unregister"] {
            return jsonOK(url, ["success": true])
        }
        if rawSegments == ["api", "groups"] {
            if method == "GET" { return handleListGroups(url, query: query) }
            if method == "POST" { return handleCreateGroup(url, body: bodyDict) }
        }
        if rawSegments.count >= 3, rawSegments[0] == "api", rawSegments[1] == "groups" {
            return handleGroupRoute(method: method, jid: rawSegments[2], tail: Array(rawSegments.dropFirst(3)), url: url, query: query, body: bodyDict, rawBody: request.httpBody)
        }
        if rawSegments == ["api", "messages"], method == "POST" {
            return handleSendMessage(url, body: bodyDict)
        }
        if rawSegments == ["api", "follow-ups"], method == "GET" {
            let chatJid = query["chatJid"] ?? ""
            let items = lock.withLock { state.followUpsBySessionKey[chatJid] ?? [] }
            return encodableOK(url, FollowUpsEnvelope(items: items))
        }
        if rawSegments.count == 4, rawSegments[0] == "api", rawSegments[1] == "follow-ups", rawSegments[3] == "action", method == "POST" {
            return handleFollowUpAction(url, messageId: rawSegments[2], body: bodyDict)
        }
        if rawSegments == ["api", "agent-profiles"], method == "GET" {
            let profiles = lock.withLock { state.agentProfiles }
            return encodableOK(url, ProfilesEnvelope(profiles: profiles))
        }
        if rawSegments == ["api", "automations"], method == "GET" {
            let items = lock.withLock { state.automations }
            return encodableOK(url, AutomationsEnvelope(automations: items))
        }
        if rawSegments.count >= 4, rawSegments[0] == "api", rawSegments[1] == "automations" {
            return handleAutomationRoute(method: method, id: rawSegments[2], tail: Array(rawSegments.dropFirst(3)), url: url, body: bodyDict)
        }
        if rawSegments == ["api", "work-items"], method == "GET" {
            guard query["needs"] == "me" else {
                return jsonError(url, status: 400, message: "请求格式不正确")
            }
            let items = lock.withLock {
                WorkItemPolicy.sortByUpdatedAtDescending(
                    state.workItems.filter { WorkItemPolicy.needsPerson($0) }
                )
            }
            return encodableOK(url, WorkItemsEnvelope(items: items))
        }
        if rawSegments.count >= 3, rawSegments[0] == "api", rawSegments[1] == "work-items" {
            return handleWorkItemRoute(method: method, id: rawSegments[2], tail: Array(rawSegments.dropFirst(3)), url: url, query: query, body: bodyDict)
        }
        if rawSegments.count == 4, rawSegments[0] == "api", rawSegments[1] == "workspaces", rawSegments[3] == "work-items", method == "GET" {
            let wsJid = rawSegments[2]
            let statusFilter = query["status"]
            if let statusFilter, !statusFilter.isEmpty, statusFilter != "open", statusFilter != "ended" {
                return jsonError(url, status: 400, message: "请求格式不正确")
            }
            let limitValue = query["limit"].flatMap(Int.init)
            let result: [WorkItem]? = lock.withLock {
                guard wsJid.hasPrefix("web:"),
                      let ws = state.workspaces.first(where: { $0.jid == wsJid }) else {
                    return nil
                }
                let wsName = ws.name
                var matched = state.workItems.filter {
                    $0.workspaceJid == wsJid || ($0.workspaceJid == nil && $0.workspaceName == wsName)
                }
                if statusFilter == "open" {
                    matched = matched.filter { !WorkItemPolicy.isEnded($0) }
                } else if statusFilter == "ended" {
                    matched = matched.filter { WorkItemPolicy.isEnded($0) }
                }
                let sorted = WorkItemPolicy.sortByUpdatedAtDescending(matched)
                if let limitValue, limitValue > 0 {
                    return Array(sorted.prefix(limitValue))
                }
                return sorted
            }
            guard let items = result else {
                return jsonError(url, status: 404, message: "工作区不存在")
            }
            return encodableOK(url, WorkItemsEnvelope(items: items))
        }
        if rawSegments.count >= 4, rawSegments[0] == "api", rawSegments[1] == "memory", rawSegments[2] == "workspaces" {
            return handleMemoryRoute(workspaceJid: rawSegments[3], tail: Array(rawSegments.dropFirst(4)), url: url, query: query)
        }
        if rawSegments == ["api", "skills"], method == "GET" {
            return encodableOK(url, SkillsEnvelope(skills: lock.withLock { state.skills }))
        }
        if rawSegments == ["api", "mcp-servers"], method == "GET" {
            return encodableOK(url, McpEnvelope(servers: lock.withLock { state.mcpServers }))
        }
        if rawSegments == ["api", "plugins"], method == "GET" {
            return encodableOK(url, PluginsEnvelope(plugins: lock.withLock { state.plugins }))
        }
        if rawSegments == ["api", "channel-accounts"], method == "GET" {
            return encodableOK(url, ChannelsEnvelope(accounts: lock.withLock { state.channelAccounts }))
        }
        if rawSegments.count == 3, rawSegments[0] == "api", rawSegments[1] == "channel-accounts", method == "GET" {
            let id = rawSegments[2]
            if let acc = lock.withLock({ state.channelAccounts.first(where: { $0.id == id }) }) {
                return encodableOK(url, acc)
            }
            return jsonError(url, status: 404, message: "Channel account not found")
        }
        if rawSegments == ["api", "usage", "stats"], method == "GET" {
            return encodableOK(url, lock.withLock { state.usageSummary })
        }
        if rawSegments == ["api", "status"], method == "GET" {
            return encodableOK(url, lock.withLock { state.monitorStatus })
        }
        return jsonError(url, status: 404, message: "DemoHub route not found: \(method) /\(rawSegments.joined(separator: "/"))")
    }

    // MARK: - Auth & Groups

    static let demoCapabilitiesMap: [String: Bool] = [
        "ws_resume": true,
        "hydrate": true,
        "include_sessions": true,
        "agents_paging": true,
        "bearer_auth": true,
        "apns": false,
        "pair_codes": false,
        "audio": true,
        "passkey_bridge": false,
    ]

    private func handleAuthMe(_ url: URL) -> (Data, HTTPURLResponse) {
        let user = lock.withLock { state.user }
        let userObj: [String: Any] = [
            "id": user.id,
            "username": user.username,
            "display_name": user.displayName ?? user.username,
            "role": user.role,
            "status": user.status ?? "active",
            "avatar_emoji": user.avatarEmoji ?? "✦",
            "avatar_color": user.avatarColor ?? "#C96442",
        ]
        return jsonOK(url, [
            "user": userObj,
            "deploymentMode": "self-hosted",
            "protocolVersion": 1,
            "features": Self.demoCapabilitiesMap,
        ])
    }

    private func handleListGroups(_ url: URL, query: [String: String]) -> (Data, HTTPURLResponse) {
        let includeSessions = query["include_sessions"] == "1" || query["include_sessions"] == "true"
        let sessionsLimit = query["sessions_limit"].flatMap(Int.init)
        let (workspaces, sessionsMap) = lock.withLock { (state.workspaces, state.sessionsByWorkspace) }

        var groupsObj: [String: Any] = [:]
        var sessionsByGroup: [String: Any] = [:]
        var sessionPagesByGroup: [String: Any] = [:]

        for ws in workspaces {
            var entry: [String: Any] = [
                "name": ws.name,
                "folder": ws.folder,
                "can_modify": ws.canModify ?? true,
                "read_only": ws.readOnly ?? false,
            ]
            if let v = ws.addedAt { entry["added_at"] = v }
            if let v = ws.interactionMode { entry["interaction_mode"] = v }
            if let v = ws.workMode { entry["work_mode"] = v }
            if let v = ws.kind { entry["kind"] = v }
            if let v = ws.isHome { entry["is_home"] = v }
            if let v = ws.isMyHome { entry["is_my_home"] = v }
            if let v = ws.executionMode { entry["execution_mode"] = v }
            if let v = ws.agentProfileId { entry["agent_profile_id"] = v }
            if let v = ws.agentProfileName { entry["agent_profile_name"] = v }
            if let v = ws.agentProfileAvatarEmoji { entry["agent_profile_avatar_emoji"] = v }
            if let v = ws.pinnedAt { entry["pinned_at"] = v }
            if let v = ws.lastMessageTime { entry["lastMessageTime"] = v }
            if let v = ws.customCwd { entry["custom_cwd"] = v }
            groupsObj[ws.jid] = entry

            if includeSessions {
                let all = SessionOrdering.sort(sessionsMap[ws.jid] ?? [])
                let slice: [SessionInfo]
                if let limit = sessionsLimit, limit > 0 {
                    slice = Array(all.prefix(limit))
                } else {
                    slice = all
                }
                sessionsByGroup[ws.jid] = slice.map(encodeSessionDict)
                var page: [String: Any] = [
                    "total": all.count,
                    "hasMore": slice.count < all.count,
                ]
                if let sessionsLimit { page["limit"] = sessionsLimit }
                sessionPagesByGroup[ws.jid] = page
            }
        }

        var payload: [String: Any] = [
            "groups": groupsObj,
            "workspace_root": "/srv/happyclaw/demo",
            "admin_host_only_mode": false,
        ]
        if includeSessions {
            payload["sessions_by_group"] = sessionsByGroup
            payload["sessions_page_by_group"] = sessionPagesByGroup
        }
        return jsonOK(url, payload)
    }

    private func handleCreateGroup(_ url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        let name = (body["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "新工作区"
        let executionMode = (body["execution_mode"] as? String) ?? "host"
        let workMode = (body["work_mode"] as? String) ?? "host"
        let customCwd = body["custom_cwd"] as? String
        let now = isoNow()
        let slug = UUID().uuidString.prefix(8).lowercased()
        let jid = "web:demo-\(slug)"
        let folder = "demo-\(slug)"
        let group = WorkspaceGroup(
            jid: jid,
            name: name,
            folder: folder,
            addedAt: now,
            interactionMode: "assistant",
            workMode: workMode,
            kind: "workspace",
            isHome: false,
            isMyHome: false,
            executionMode: executionMode,
            lastMessageTime: now,
            customCwd: customCwd,
            canModify: true
        )
        let defaultSession = SessionInfo(
            id: "main",
            name: "主对话",
            kind: "conversation",
            status: "idle",
            createdAt: now,
            lastActiveAt: now
        )
        lock.withLock {
            state.workspaces.append(group)
            state.sessionsByWorkspace[jid] = [defaultSession]
            state.filesByWorkspaceAndSubpath["\(jid)::"] = HappyClawFixtures.files
        }
        return jsonOK(url, [
            "success": true,
            "jid": jid,
            "group": [
                "name": group.name,
                "folder": group.folder,
                "added_at": now,
                "interaction_mode": "assistant",
                "work_mode": workMode,
                "kind": "workspace",
                "is_home": false,
                "is_my_home": false,
                "execution_mode": executionMode,
                "lastMessageTime": now,
                "can_modify": true,
            ],
        ])
    }

    // MARK: - /api/groups/:jid/*

    private func handleGroupRoute(
        method: String,
        jid: String,
        tail: [String],
        url: URL,
        query: [String: String],
        body: [String: Any],
        rawBody: Data?
    ) -> (Data, HTTPURLResponse) {
        if tail.isEmpty {
            if method == "PATCH" {
                let pinnedAt: String? = lock.withLock {
                    guard let idx = state.workspaces.firstIndex(where: { $0.jid == jid }) else { return nil }
                    let old = state.workspaces[idx]
                    let newName = (body["name"] as? String) ?? old.name
                    let newWorkMode = (body["work_mode"] as? String) ?? old.workMode
                    let newPinnedAt: String?
                    if let isPinned = body["is_pinned"] as? Bool {
                        newPinnedAt = isPinned ? isoNow() : nil
                    } else {
                        newPinnedAt = old.pinnedAt
                    }
                    state.workspaces[idx] = WorkspaceGroup(
                        jid: old.jid, name: newName, folder: old.folder, addedAt: old.addedAt,
                        interactionMode: old.interactionMode, workMode: newWorkMode, kind: old.kind,
                        isHome: old.isHome, isMyHome: old.isMyHome, executionMode: old.executionMode,
                        agentProfileId: old.agentProfileId, agentProfileName: old.agentProfileName,
                        agentProfileAvatarEmoji: old.agentProfileAvatarEmoji, pinnedAt: newPinnedAt,
                        lastMessageTime: old.lastMessageTime, readOnly: old.readOnly,
                        customCwd: old.customCwd, canModify: old.canModify
                    )
                    return newPinnedAt
                }
                var resp: [String: Any] = ["success": true]
                if let pinnedAt { resp["pinned_at"] = pinnedAt }
                return jsonOK(url, resp)
            }
            if method == "DELETE" {
                lock.withLock {
                    state.workspaces.removeAll { $0.jid == jid }
                    state.sessionsByWorkspace.removeValue(forKey: jid)
                    clearBackgroundTasksForWorkspaceLocked(jid: jid)
                }
                return jsonOK(url, ["success": true])
            }
        }

        guard let head = tail.first else {
            return jsonError(url, status: 404, message: "Group route not found")
        }

        switch head {
        case "agents":
            if tail.count >= 3, tail[2] == "background-tasks" {
                return handleBackgroundTasksSubroute(method: method, jid: jid, agentId: tail[1], tail: Array(tail.dropFirst(3)), url: url)
            }
            let limit = query["limit"].flatMap(Int.init)
            let offset = max(0, query["offset"].flatMap(Int.init) ?? 0)
            let all = lock.withLock { SessionOrdering.sort(state.sessionsByWorkspace[jid] ?? []) }
            let dropped = offset < all.count ? Array(all.dropFirst(offset)) : []
            let page = limit.map { Array(dropped.prefix(max(0, $0))) } ?? dropped
            var payload: [String: Any] = [
                "agents": page.map(encodeSessionDict),
                "total": all.count,
                "hasMore": offset + page.count < all.count,
                "offset": offset,
            ]
            if let limit { payload["limit"] = limit }
            return jsonOK(url, payload)

        case "sessions":
            return handleSessionsSubroute(method: method, jid: jid, tail: Array(tail.dropFirst()), url: url, query: query, body: body)

        case "messages":
            return handleMessagesSubroute(method: method, jid: jid, tail: Array(tail.dropFirst()), url: url, query: query)

        case "interrupt":
            let interrupted = interruptActiveTurn(runtimeJid: jid)
            return jsonOK(url, ["success": true, "interrupted": interrupted])

        case "reset-session":
            let sid = (body["agentId"] as? String) ?? "main"
            let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
            lock.withLock {
                state.messagesBySessionKey[key] = []
                clearBackgroundTasksForSessionLocked(key: key)
                state.contextUsageBySessionKey[key] = ContextUsage(usedTokens: 0, contextWindow: 200_000, percentage: 0, model: "claude-opus-4-6", updatedAt: isoNow())
            }
            return jsonOK(url, ["success": true])

        case "turn-traces":
            guard tail.count >= 2 else { return jsonError(url, status: 404, message: "Missing turnId") }
            let turnId = tail[1]
            let trace = lock.withLock { state.turnTracesByKey["\(jid)::\(turnId)"] } ?? TurnTraceData(
                turnId: turnId,
                thinking: "分析当前上下文与历史记忆，整理可执行方案。",
                thinkingDurationMs: 1_400,
                steps: [
                    StreamingStep(
                        id: "demo-trace-thinking-\(turnId)",
                        kind: .thinking,
                        at: 1_796_000_000_000,
                        endedAt: 1_796_000_001_400,
                        status: .done,
                        text: "分析当前上下文与历史记忆，整理可执行方案。",
                        title: "分析当前上下文与历史记忆",
                        durationMs: 1_400
                    ),
                ],
                createdAt: isoNow()
            )
            return encodableOK(url, trace)

        case "context-usage":
            let sid = query["agentId"]
            let key = sid.map { SessionAddress.runtimeJid(workspaceJid: jid, sessionId: $0) } ?? jid
            let usage = lock.withLock {
                state.contextUsageBySessionKey[key] ?? ContextUsage(usedTokens: 12_400, contextWindow: 200_000, percentage: 6.2, model: "claude-opus-4-6", updatedAt: isoNow())
            }
            return encodableOK(url, usage)

        case "model-options":
            return jsonOK(url, buildModelSelectionJSON(workspaceJid: jid, sessionId: nil))

        case "model-selection":
            if method == "PUT" {
                let sid = (body["agentId"] as? String) ?? "main"
                let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
                let configId = body["modelConfigId"] as? String
                let model = body["model"] as? String
                let effort = body["effort"] as? String
                lock.withLock {
                    if configId == nil && model == nil && effort == nil {
                        state.modelOverrideBySessionKey.removeValue(forKey: key)
                    } else {
                        state.modelOverrideBySessionKey[key] = ModelOverrideState(
                            modelConfigId: configId,
                            model: model,
                            effort: effort
                        )
                    }
                }
                return jsonOK(url, buildModelSelectionJSON(workspaceJid: jid, sessionId: sid))
            }
            return jsonOK(url, buildModelSelectionJSON(workspaceJid: jid, sessionId: query["agentId"]))

        case "files":
            return handleFilesSubroute(method: method, jid: jid, tail: Array(tail.dropFirst()), url: url, query: query, rawBody: rawBody)

        case "directories":
            return jsonError(url, status: 403, message: "演示模式不修改工作区文件")

        case "git":
            if tail.count >= 2, tail[1] == "status" {
                return encodableOK(url, HappyClawFixtures.gitReviewStatus)
            }
            if tail.count >= 2, tail[1] == "diff" {
                return encodableOK(url, HappyClawFixtures.gitReviewDiff)
            }
            return jsonError(url, status: 404, message: "Git route not found")

        default:
            return jsonError(url, status: 404, message: "Unsupported group subroute: \(head)")
        }
    }

    private func handleSessionsSubroute(
        method: String,
        jid: String,
        tail: [String],
        url: URL,
        query: [String: String],
        body: [String: Any]
    ) -> (Data, HTTPURLResponse) {
        if tail.isEmpty, method == "POST" {
            let now = isoNow()
            let count = lock.withLock { (state.sessionsByWorkspace[jid]?.count ?? 0) + 1 }
            let rawName = (body["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (rawName?.isEmpty == false) ? rawName! : "新对话 #\(count)"
            let created = SessionInfo(
                id: "demo-sess-\(UUID().uuidString.prefix(8).lowercased())",
                name: name,
                kind: "conversation",
                status: "idle",
                createdAt: now,
                lastActiveAt: now,
                lastMessagePreview: "新建会话，准备就绪"
            )
            let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: created.id)
            lock.withLock {
                state.sessionsByWorkspace[jid, default: []].insert(created, at: 0)
                state.messagesBySessionKey[key] = []
                if let cfg = body["modelConfigId"] as? String, !cfg.isEmpty {
                    state.modelOverrideBySessionKey[key] = ModelOverrideState(
                        modelConfigId: cfg,
                        model: body["model"] as? String,
                        effort: nil
                    )
                }
            }
            return jsonOK(url, ["session": encodeSessionDict(created)])
        }

        guard let sid = tail.first else {
            return jsonError(url, status: 404, message: "Session not found")
        }

        if tail.count == 2, tail[1] == "hydrate", method == "GET" {
            let limit = max(1, query["limit"].flatMap(Int.init) ?? 50)
            let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
            let (page, hasMore, followUps, usage) = lock.withLock { () -> ([ChatMessage], Bool, [QueuedFollowUp], ContextUsage) in
                let all = state.messagesBySessionKey[key] ?? []
                let slice = Array(all.suffix(limit))
                let fu = state.followUpsBySessionKey[key] ?? []
                let ctx = state.contextUsageBySessionKey[key] ?? ContextUsage(usedTokens: 12_400, contextWindow: 200_000, percentage: 6.2, model: "claude-opus-4-6", updatedAt: isoNow())
                return (Array(slice.reversed()), all.count > slice.count, fu, ctx)
            }
            return jsonOK(url, [
                "messages": page.map(encodeMessageDict),
                "hasMore": hasMore,
                "modelSelection": buildModelSelectionJSON(workspaceJid: jid, sessionId: sid),
                "followUps": followUps.map(encodeFollowUpDict),
                "contextUsage": encodeContextUsageDict(usage),
            ])
        }

        if tail.count == 1, method == "PATCH" {
            let pinnedAt: String? = lock.withLock {
                guard var list = state.sessionsByWorkspace[jid],
                      let idx = list.firstIndex(where: { $0.id == sid }) else { return nil }
                let old = list[idx]
                let newName = (body["name"] as? String) ?? old.name
                let newPinnedAt: String?
                if let pinned = body["pinned"] as? Bool {
                    newPinnedAt = pinned ? isoNow() : nil
                } else {
                    newPinnedAt = old.pinnedAt
                }
                list[idx] = SessionInfo(
                    id: old.id, name: newName, kind: old.kind, status: old.status,
                    createdAt: old.createdAt, lastActiveAt: old.lastActiveAt,
                    pinnedAt: newPinnedAt, lastMessagePreview: old.lastMessagePreview,
                    sourceKind: old.sourceKind, linkedImGroups: old.linkedImGroups
                )
                state.sessionsByWorkspace[jid] = list
                return newPinnedAt
            }
            var resp: [String: Any] = ["success": true]
            if let pinnedAt { resp["pinned_at"] = pinnedAt }
            return jsonOK(url, resp)
        }

        if tail.count == 1, method == "DELETE" {
            let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
            lock.withLock {
                state.sessionsByWorkspace[jid]?.removeAll { $0.id == sid }
                state.messagesBySessionKey.removeValue(forKey: key)
                state.followUpsBySessionKey.removeValue(forKey: key)
            }
            return jsonOK(url, ["success": true])
        }

        return jsonError(url, status: 404, message: "Unsupported session subroute")
    }

    private func handleMessagesSubroute(
        method: String,
        jid: String,
        tail: [String],
        url: URL,
        query: [String: String]
    ) -> (Data, HTTPURLResponse) {
        if method == "DELETE", let messageId = tail.first {
            let key = jid
            lock.withLock { state.messagesBySessionKey[key]?.removeAll { $0.id == messageId } }
            let (wsJid, sid) = SessionAddress.split(key)
            var frame: [String: Any] = [
                "type": "message_deleted",
                "chatJid": wsJid,
                "messageChatJid": key,
                "messageId": messageId,
            ]
            if let sid { frame["agentId"] = sid }
            broadcastWSFrame(frame)
            return jsonOK(url, ["success": true])
        }

        guard let sid = query["agentId"], !sid.isEmpty else {
            return jsonError(url, status: 400, message: "sessionId is required", code: "session_required")
        }
        let limit = max(1, query["limit"].flatMap(Int.init) ?? 50)
        let beforeSeq = query["beforeSequence"].flatMap(Int.init)
        let beforeTs = query["before"]
        let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)

        let (pageNewestFirst, hasMore) = lock.withLock { () -> ([ChatMessage], Bool) in
            let all = state.messagesBySessionKey[key] ?? []
            let filtered: [ChatMessage]
            if let beforeSeq {
                filtered = all.filter { ($0.ingestSequence ?? Int.max) < beforeSeq }
            } else if let beforeTs, !beforeTs.isEmpty {
                filtered = all.filter { $0.timestamp < beforeTs }
            } else {
                filtered = all
            }
            let slice = Array(filtered.suffix(limit))
            return (Array(slice.reversed()), filtered.count > slice.count)
        }
        return jsonOK(url, [
            "messages": pageNewestFirst.map(encodeMessageDict),
            "hasMore": hasMore,
        ])
    }

    private func handleSendMessage(_ url: URL, body: [String: Any]) -> (Data, HTTPURLResponse) {
        guard let wsJid = body["chatJid"] as? String,
              let sid = body["agentId"] as? String, !sid.isEmpty else {
            return jsonError(url, status: 400, message: "sessionId is required", code: "session_required")
        }
        let content = (body["content"] as? String) ?? ""
        let clientMessageId = body["clientMessageId"] as? String
        let followUpBehavior = (body["followUpBehavior"] as? String) ?? "queue"
        let parsedAttachments: [MessageAttachment]? = {
            guard let rawList = body["attachments"] as? [[String: Any]], !rawList.isEmpty else { return nil }
            let list: [MessageAttachment] = rawList.compactMap { dict in
                if dict["ref"] is String, let bytes = try? JSONSerialization.data(withJSONObject: dict) {
                    return try? JSONDecoder().decode(MessageAttachment.self, from: bytes)
                }
                guard let data = dict["data"] as? String else { return nil }
                return MessageAttachment(type: dict["type"] as? String ?? "image", data: data,
                    mimeType: dict["mimeType"] as? String, name: dict["name"] as? String ?? dict["fileName"] as? String)
            }
            return list.isEmpty ? nil : list
        }()
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let now = isoNow()

        return lock.withLock {
            if let cid = clientMessageId, let existing = state.dedupMessageByClientId[cid] {
                if existing.content != content {
                    return jsonError(url, status: 409, message: "clientMessageId was already used for a different message")
                }
                return jsonOK(url, [
                    "success": true,
                    "messageId": existing.messageId,
                    "timestamp": existing.timestamp,
                    "deduplicated": true,
                ])
            }

            if content.trimmingCharacters(in: .whitespacesAndNewlines) == "/clear" {
                state.messagesBySessionKey[key] = []
                state.contextUsageBySessionKey[key] = ContextUsage(usedTokens: 0, contextWindow: 200_000, percentage: 0, model: "claude-opus-4-6", updatedAt: now)
                return jsonOK(url, ["success": true, "cleared": true, "timestamp": now])
            }

            if state.activeTurns[key] != nil {
                let followUpId = "demo-fu-\(UUID().uuidString.prefix(8).lowercased())"
                let item = QueuedFollowUp(
                    id: followUpId,
                    chatJid: key,
                    sender: state.user.id,
                    senderName: state.user.displayName ?? "我",
                    content: content,
                    timestamp: now,
                    deliveryStatus: "queued",
                    deliveryMode: followUpBehavior,
                    deliveryUpdatedAt: now
                )
                if let cid = clientMessageId { state.dedupMessageByClientId[cid] = (content, followUpId, now) }
                state.followUpsBySessionKey[key, default: []].append(item)
                broadcastWSFrameLocked([
                    "type": "follow_up_update",
                    "chatJid": wsJid,
                    "agentId": sid,
                    "items": (state.followUpsBySessionKey[key] ?? []).map(encodeFollowUpDict),
                ])
                return jsonOK(url, [
                    "success": true,
                    "messageId": followUpId,
                    "timestamp": now,
                    "disposition": "queued",
                ])
            }

            let userMsgId = "demo-u-\(UUID().uuidString.prefix(8).lowercased())"
            let runId = "demo-run-\(UUID().uuidString.prefix(8).lowercased())"
            let seq = state.nextIngestSequence
            state.nextIngestSequence += 1
            let userMsg = ChatMessage(
                id: userMsgId,
                chatJid: key,
                sender: state.user.id,
                senderName: "我",
                content: content,
                timestamp: now,
                isFromMe: false,
                clientMessageId: clientMessageId,
                attachments: parsedAttachments,
                ingestSequence: seq
            )
            state.messagesBySessionKey[key, default: []].append(userMsg)
            if let cid = clientMessageId { state.dedupMessageByClientId[cid] = (content, userMsgId, now) }
            broadcastWSFrameLocked([
                "type": "new_message",
                "chatJid": wsJid,
                "agentId": sid,
                "message": encodeMessageDict(userMsg),
            ])
            startScriptedTurnLocked(workspaceJid: wsJid, sessionId: sid, sessionKey: key, runId: runId, prompt: content)

            return jsonOK(url, [
                "success": true,
                "messageId": userMsgId,
                "timestamp": now,
                "disposition": "started",
                "runId": runId,
            ])
        }
    }

    private func handleFollowUpAction(_ url: URL, messageId: String, body: [String: Any]) -> (Data, HTTPURLResponse) {
        let chatJid = (body["chatJid"] as? String) ?? ""
        let action = (body["action"] as? String) ?? ""
        let content = body["content"] as? String
        let now = isoNow()

        let result: (ok: Bool, items: [QueuedFollowUp], released: ChatMessage?) = lock.withLock {
            var list = state.followUpsBySessionKey[chatJid] ?? []
            guard let idx = list.firstIndex(where: { $0.id == messageId }) else {
                return (false, list, nil)
            }
            var released: ChatMessage?
            switch action {
            case "cancel":
                list.remove(at: idx)
            case "edit":
                if let trimmed = content?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    let old = list[idx]
                    list[idx] = QueuedFollowUp(
                        id: old.id, chatJid: old.chatJid, sender: old.sender, senderName: old.senderName,
                        content: trimmed, timestamp: old.timestamp, deliveryStatus: old.deliveryStatus,
                        deliveryMode: old.deliveryMode, deliveryUpdatedAt: now, attachments: old.attachments
                    )
                }
            case "move_up" where idx > 0:
                list.swapAt(idx, idx - 1)
            case "move_down" where idx < list.count - 1:
                list.swapAt(idx, idx + 1)
            case "steer", "interrupt_and_run":
                let item = list.remove(at: idx)
                let seq = state.nextIngestSequence
                state.nextIngestSequence += 1
                let msg = ChatMessage(
                    id: item.id, chatJid: chatJid, sender: item.sender, senderName: item.senderName,
                    content: item.content, timestamp: item.timestamp,
                    isFromMe: false, deliveryStatus: "released", deliveryUpdatedAt: now,
                    attachments: item.attachments, ingestSequence: seq
                )
                state.messagesBySessionKey[chatJid, default: []].append(msg)
                released = msg
            default:
                break
            }
            state.followUpsBySessionKey[chatJid] = list
            return (true, list, released)
        }

        guard result.ok else {
            return jsonError(url, status: 404, message: "Follow-up not found")
        }
        let (wsJid, sid) = SessionAddress.split(chatJid)
        var frame: [String: Any] = [
            "type": "follow_up_update",
            "chatJid": wsJid,
            "items": result.items.map(encodeFollowUpDict),
        ]
        if let sid { frame["agentId"] = sid }
        broadcastWSFrame(frame)
        if let released = result.released {
            var msgFrame: [String: Any] = ["type": "new_message", "chatJid": wsJid, "message": encodeMessageDict(released)]
            if let sid { msgFrame["agentId"] = sid }
            broadcastWSFrame(msgFrame)
        }
        return jsonOK(url, ["ok": true])
    }
}
