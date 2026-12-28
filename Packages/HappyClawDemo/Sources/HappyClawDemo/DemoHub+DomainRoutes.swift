import Foundation
import HappyClawCore
import HappyClawKit

extension DemoHub {
    // MARK: - Files, Automations, Work Items & Memory

    func handleFilesSubroute(
        method: String,
        jid: String,
        tail: [String],
        url: URL,
        query: [String: String],
        rawBody: Data?
    ) -> (Data, HTTPURLResponse) {
        if tail.isEmpty {
            if method == "GET" {
                let subpath = query["path"] ?? ""
                let agent = query["agentId"] ?? ""
                let entries = lock.withLock {
                    if !agent.isEmpty, let scoped = state.filesByWorkspaceAndSubpath["\(jid)::\(agent)::\(subpath)"] {
                        return scoped
                    }
                    return state.filesByWorkspaceAndSubpath["\(jid)::\(subpath)"] ?? (subpath.isEmpty ? HappyClawFixtures.files : [])
                }
                return encodableOK(url, FilesEnvelope(files: entries))
            }
            if method == "POST" {
                let uploadedName = extractMultipartFilename(rawBody) ?? "uploaded.txt"
                let entry = WorkspaceFileEntry(name: uploadedName, path: uploadedName, type: "file", size: rawBody?.count ?? 0)
                lock.withLock {
                    var root = state.filesByWorkspaceAndSubpath["\(jid)::"] ?? HappyClawFixtures.files
                    if !root.contains(where: { $0.path == entry.path }) { root.append(entry) }
                    state.filesByWorkspaceAndSubpath["\(jid)::"] = root
                }
                return jsonOK(url, ["files": [uploadedName]])
            }
        }
        if tail.count >= 2, tail[0] == "content" {
            let decodedPath = decodeBase64URLPath(tail[1])
            if method == "GET" {
                let agent = query["agentId"] ?? ""
                let text = lock.withLock { () -> String? in
                    if let (bytes, _) = state.workspaceBytes["\(jid)::\(agent)::\(decodedPath)"]
                        ?? state.workspaceBytes["\(jid)::::\(decodedPath)"],
                       let uploaded = String(data: bytes, encoding: .utf8) {
                        return uploaded
                    }
                    return state.fileContentsByPath[decodedPath]
                } ?? HappyClawFixtures.reviewText(path: decodedPath)
                return encodableOK(url, WorkspaceTextContent(content: text, size: text.utf8.count))
            }
            if method == "PUT" {
                return jsonError(url, status: 403, message: "演示文件为只读，可下载分享")
            }
        }
        if tail.count == 1, tail[0] == "open-directory", method == "POST" {
            return jsonOK(url, ["success": true])
        }
        if tail.count >= 2, tail[0] == "download", method == "GET" {
            let decodedPath = decodeBase64URLPath(tail[1])
            let kind = WorkspaceFileKind.classify(decodedPath)
            #if DEBUG
            if kind == .image {
                let png = Self.demoWorkspaceImageBytes(for: decodedPath)
                if let http = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "image/png", "Content-Length": "\(png.count)"]
                ) {
                    return (png, http)
                }
            }
            #endif
            if !kind.isTextBased {
                return jsonError(url, status: 403, message: "演示模式仅提供文本文件预览与分享")
            }
            let text = lock.withLock { state.fileContentsByPath[decodedPath] } ?? HappyClawFixtures.reviewText(path: decodedPath)
            let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain; charset=utf-8"])!
            return (Data(text.utf8), http)
        }
        if method == "DELETE" {
            return jsonError(url, status: 403, message: "演示模式不修改工作区文件")
        }
        return jsonError(url, status: 404, message: "Unsupported files route")
    }

    func handleAutomationRoute(method: String, id: String, tail: [String], url: URL, body: [String: Any] = [:]) -> (Data, HTTPURLResponse) {
        guard let action = tail.first else { return jsonError(url, status: 404, message: "Missing automation action") }
        switch action {
        case "pause", "resume":
            let newStatus = action == "pause" ? "paused" : "active"
            lock.withLock {
                if let idx = state.automations.firstIndex(where: { $0.id == id }) {
                    let old = state.automations[idx]
                    state.automations[idx] = AutomationItem(
                        id: old.id, name: old.name, prompt: old.prompt, status: newStatus,
                        schedule: old.schedule, silentWhenIdle: old.silentWhenIdle,
                        nextRunAt: newStatus == "active" ? "即将运行" : "已暂停",
                        lastRunAt: old.lastRunAt, lastRunStatus: old.lastRunStatus,
                        workspaceJid: old.workspaceJid
                    )
                }
            }
            broadcastWSFrame(["type": "automation_changed", "id": id, "deleted": false])
            return jsonOK(url, ["success": true])

        case "run":
            let now = isoNow()
            let record = AutomationRunRecord(id: "demo-run-\(UUID().uuidString.prefix(6).lowercased())", status: "succeeded", startedAt: now, finishedAt: now, summary: "已在 DemoHub 立即触发执行并完成。")
            lock.withLock {
                state.automationRunsById[id, default: []].insert(record, at: 0)
                if let idx = state.automations.firstIndex(where: { $0.id == id }) {
                    let old = state.automations[idx]
                    state.automations[idx] = AutomationItem(
                        id: old.id, name: old.name, prompt: old.prompt, status: old.status,
                        schedule: old.schedule, silentWhenIdle: old.silentWhenIdle,
                        nextRunAt: old.nextRunAt, lastRunAt: "刚刚", lastRunStatus: "succeeded",
                        workspaceJid: old.workspaceJid
                    )
                }
            }
            broadcastWSFrame(["type": "automation_changed", "id": id, "deleted": false])
            return jsonOK(url, ["success": true])

        case "runs":
            if tail.count == 1, method == "GET" {
                let runs = lock.withLock { state.automationRunsById[id] ?? HappyClawFixtures.automationRuns }
                return encodableOK(url, AutomationRunsEnvelope(runs: runs))
            }
            if tail.count == 2, tail[1] == "read", method == "POST" {
                let runIds = Set(body["runIds"] as? [String] ?? [])
                if !runIds.isEmpty {
                    let readAt = isoNow()
                    lock.withLock {
                        var runs = state.automationRunsById[id] ?? HappyClawFixtures.automationRuns
                        for idx in runs.indices where runIds.contains(runs[idx].id) {
                            runs[idx].readAt = readAt
                        }
                        state.automationRunsById[id] = runs
                    }
                }
                return jsonOK(url, ["success": true])
            }
            if tail.count == 3, tail[2] == "cancel", method == "POST" {
                let runId = tail[1]
                lock.withLock {
                    if var runs = state.automationRunsById[id], let idx = runs.firstIndex(where: { $0.id == runId }) {
                        let old = runs[idx]
                        runs[idx] = AutomationRunRecord(id: old.id, status: "cancelled", startedAt: old.startedAt, finishedAt: isoNow(), summary: old.summary, silenced: old.silenced)
                        state.automationRunsById[id] = runs
                    }
                }
                return jsonOK(url, ["success": true])
            }
            return jsonError(url, status: 404, message: "Unsupported automation runs route")

        default:
            return jsonError(url, status: 404, message: "Unsupported automation action: \(action)")
        }
    }

    func handleWorkItemRoute(
        method: String, id: String, tail: [String], url: URL,
        query: [String: String] = [:], body: [String: Any]? = nil
    ) -> (Data, HTTPURLResponse) {
        if tail == ["followup"], method == "POST" {
            return handleWorkItemFollowupRoute(id: id, url: url, body: body)
        }
        if tail.isEmpty, method == "GET" {
            let (item, events) = lock.withLock {
                (state.workItems.first { $0.id == id }, state.workItemEventsByID[id] ?? [])
            }
            guard let item else {
                return jsonError(url, status: 404, message: "Work item not found")
            }
            let includeMessages = query["includeMessages"] == "1" || query["includeMessages"] == "true"
            let limit = min(max(query["messageLimit"].flatMap(Int.init) ?? 10, 1), 30)
            let recent = includeMessages ? Array(HappyClawFixtures.workItemRecentMessages(for: id).suffix(limit)) : []
            return encodableOK(url, WorkItemDetailPayload(item: item, recentMessages: recent, events: events))
        }
        if tail.count == 1, (tail[0] == "approve" || tail[0] == "stop"), method == "POST" {
            let approve = tail[0] == "approve"
            let now = isoNow()
            let updated: WorkItem? = lock.withLock {
                guard let idx = state.workItems.firstIndex(where: { $0.id == id }) else { return nil }
                let old = state.workItems[idx]
                let next = WorkItem(
                    id: old.id,
                    title: old.title,
                    status: approve ? "open" : "ended",
                    workspaceName: old.workspaceName,
                    summary: approve ? "已批准执行（DemoHub）" : "已拒绝并停止（DemoHub）",
                    updatedAt: now,
                    workspaceJid: old.workspaceJid,
                    agentId: old.agentId,
                    stage: approve ? "working" : "stopped",
                    attention: nil,
                    origin: old.origin,
                    originAgentId: old.originAgentId,
                    endedAt: approve ? nil : now,
                    seq: old.seq,
                    lastEvidence: old.lastEvidence,
                    evidenceStatus: approve ? old.evidenceStatus : WorkEvidenceStatus.notApplicable.rawValue,
                    artifacts: old.artifacts,
                    originSessionName: old.originSessionName,
                    model: old.model,
                    effort: old.effort,
                    delegationDepth: old.delegationDepth,
                    lastReport: old.lastReport,
                    outcome: approve ? nil : "stopped",
                    createdAt: old.createdAt
                )
                state.workItems[idx] = next
                return next
            }
            guard let updated else { return jsonError(url, status: 404, message: "Work item not found") }
            broadcastWorkItemUpdate(updated)
            return encodableOK(url, WorkItemEnvelope(item: updated))
        }
        return jsonError(url, status: 404, message: "Unsupported work item route")
    }

    func handleMemoryRoute(method: String, workspaceJid: String, tail: [String], url: URL,
                           query: [String: String], rawBody: Data?) -> (Data, HTTPURLResponse) {
        if tail.first == "dream" {
            return handleDream(method: method, jid: workspaceJid, tail: tail, url: url, body: decodeJSONBody(rawBody))
        }
        guard tail.first == "items" else { return jsonError(url, status: 404, message: "Memory route not found") }
        let items = lock.withLock { state.memoriesByWorkspace[workspaceJid] ?? HappyClawFixtures.memories }
        if tail.count == 1 {
            return encodableOK(url, MemoryItemsEnvelope(items: items))
        }
        if tail.count == 2, tail[1] == "search" {
            let q = (query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let filtered = q.isEmpty ? items : items.filter { $0.title.lowercased().contains(q) || $0.content.lowercased().contains(q) }
            return encodableOK(url, MemoryItemsEnvelope(items: filtered))
        }
        let itemId = tail[1]
        let found = items.first(where: { $0.id == itemId }) ?? items.first ?? WorkspaceMemoryItem(id: itemId, kind: .fact, title: itemId, content: "")
        if tail.count == 2 {
            return encodableOK(url, MemoryItemEnvelope(item: found))
        }
        if tail.count == 3, tail[2] == "versions" {
            let page = HappyClawFixtures.memoryVersionPage(found)
            return encodableOK(url, MemoryVersionsWire(versions: page.versions, nextCursor: page.nextCursor))
        }
        return jsonError(url, status: 404, message: "Memory subroute not found")
    }

    // MARK: - Wire Encoding Helpers

    func buildModelSelectionJSON(workspaceJid: String, sessionId: String?) -> [String: Any] {
        let override: ModelOverrideState? = sessionId.flatMap { sid in
            let key = SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sid)
            return lock.withLock { state.modelOverrideBySessionKey[key] }
        }
        var dict: [String: Any] = [
            "default": [
                "source": "agent",
                "modelConfigId": "conn-anthropic",
                "connectionMissing": false,
                "model": "claude-opus-4-6",
                "effort": "high",
            ],
            "options": [
                [
                    "id": "conn-anthropic",
                    "name": "Anthropic Official",
                    "kind": "official",
                    "model": "claude-opus-4-6",
                    "usable": true,
                    "models": [
                        ["id": "claude-opus-4-6", "displayName": "Claude Opus 4.6", "efforts": ["low", "medium", "high", "max"], "defaultEffort": "high", "contextWindow": 200_000],
                        ["id": "claude-sonnet-4-6", "displayName": "Claude Sonnet 4.6", "efforts": ["low", "medium", "high"], "defaultEffort": "medium", "contextWindow": 200_000],
                        ["id": "claude-haiku-4-5", "displayName": "Claude Haiku 4.5", "contextWindow": 200_000],
                    ],
                ],
                [
                    "id": "conn-relay",
                    "name": "团队 API 中转站",
                    "kind": "third_party",
                    "model": "",
                    "usable": true,
                    "models": [
                        ["id": "", "displayName": "由中转站决定"],
                    ],
                ],
                [
                    "id": "conn-codex",
                    "name": "OpenAI Codex",
                    "kind": "codex",
                    "model": "gpt-5.4",
                    "usable": true,
                    "codex": [
                        "defaultModel": "gpt-5.4",
                        "defaultEffort": "high",
                        "needsReauth": false,
                        "models": [
                            ["value": "gpt-5.4", "label": "GPT-5.4", "efforts": ["low", "medium", "high", "xhigh"], "defaultEffort": "high"],
                        ],
                    ],
                ],
            ],
        ]
        if let configId = override?.modelConfigId { dict["selectedModelConfigId"] = configId }
        if let model = override?.model { dict["selectedModel"] = model }
        if let effort = override?.effort { dict["selectedEffort"] = effort }
        return dict
    }

    func encodeSessionDict(_ session: SessionInfo) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(session),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["id": session.id, "name": session.name, "created_at": session.createdAt]
        }
        return dict
    }

    func encodeMessageDict(_ message: ChatMessage) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(message),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["id": message.id, "chat_jid": message.chatJid, "sender": message.sender, "sender_name": message.senderName, "content": message.content, "timestamp": message.timestamp, "is_from_me": message.isFromMe]
        }
        return dict
    }

    func encodeFollowUpDict(_ item: QueuedFollowUp) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(item),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["id": item.id, "chat_jid": item.chatJid, "sender": item.sender, "sender_name": item.senderName, "content": item.content, "timestamp": item.timestamp]
        }
        return dict
    }

    func encodeContextUsageDict(_ usage: ContextUsage) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(usage),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    func decodeJSONBody(_ data: Data?) -> [String: Any] {
        guard let data, !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    func decodeBase64URLPath(_ encoded: String) -> String {
        var base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = base64.count % 4
        if rem != 0 { base64.append(String(repeating: "=", count: 4 - rem)) }
        if let data = Data(base64Encoded: base64), let decoded = String(data: data, encoding: .utf8) {
            return decoded
        }
        return encoded
    }

    private func extractMultipartFilename(_ data: Data?) -> String? {
        guard let data, let text = String(data: data.prefix(2048), encoding: .utf8),
              let range = text.range(of: "filename=\"") else { return nil }
        let rest = text[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    func jsonOK(_ url: URL, _ object: Any) -> (Data, HTTPURLResponse) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        return (data, http)
    }

    func encodableOK<T: Encodable>(_ url: URL, _ value: T) -> (Data, HTTPURLResponse) {
        let data = (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
        let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        return (data, http)
    }

    func jsonError(_ url: URL, status: Int, message: String, code: String? = nil, explanation: String? = nil) -> (Data, HTTPURLResponse) {
        var obj: [String: Any] = ["error": message]
        if let code { obj["code"] = code }
        if let explanation { obj["message"] = explanation }
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        return (data, http)
    }
}

struct FollowUpsEnvelope: Encodable { let items: [QueuedFollowUp] }
struct ProfilesEnvelope: Encodable { let profiles: [AgentProfile] }
struct AutomationsEnvelope: Encodable { let automations: [AutomationItem] }
struct AutomationRunsEnvelope: Encodable { let runs: [AutomationRunRecord] }
struct WorkItemsEnvelope: Encodable { let items: [WorkItem] }
struct WorkItemEnvelope: Encodable { let item: WorkItem }
struct MemoryItemsEnvelope: Encodable { let items: [WorkspaceMemoryItem] }
struct MemoryItemEnvelope: Encodable { let item: WorkspaceMemoryItem }
struct MemoryVersionsWire: Encodable { let versions: [WorkspaceMemoryItem]; let nextCursor: String? }
struct SkillsEnvelope: Encodable { let skills: [SkillItem] }
struct McpEnvelope: Encodable { let servers: [McpServerItem] }
struct PluginsEnvelope: Encodable { let plugins: [PluginItem] }
struct ChannelsEnvelope: Encodable { let accounts: [ChannelAccountItem] }
struct FilesEnvelope: Encodable { let files: [WorkspaceFileEntry] }
