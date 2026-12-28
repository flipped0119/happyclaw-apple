import Foundation
import Network

/// HTTP route dispatch, strict JID/session validation, and JSON fixture payloads for
/// `LoopbackHappyClawUITestServer`. Split out from transport code to keep both files
/// concise and easy to extend as new API endpoints are added.
extension LoopbackHappyClawUITestServer {
    private static let knownWorkspaceJids: Set<String> = [workspaceJid, secondaryWorkspaceJid]
    private static let knownGroupJids: Set<String> = [
        workspaceJid, secondaryWorkspaceJid, runtimeJid, secondaryRuntimeJid,
    ]
    private static let knownGroupSuffixes: [String] = [
        "/hydrate", "/agents", "/sessions", "/messages",
        "/context-usage", "/files", "/model-options", "/model-selection",
    ]

    private static let testUserPayload: [String: String] = [
        "id": "user-1",
        "username": expectedUsername,
        "display_name": "E2E Tester",
        "role": "admin",
        "status": "active",
    ]

    private static func extractValidatedJid(
        from path: String,
        prefix: String,
        suffix: String,
        allowed: Set<String>
    ) -> String? {
        guard path.hasPrefix(prefix), path.hasSuffix(suffix) else { return nil }
        let start = path.index(path.startIndex, offsetBy: prefix.count)
        let end = path.index(path.endIndex, offsetBy: -suffix.count)
        guard start < end else { return nil }
        let raw = String(path[start..<end])
        let jid = raw.removingPercentEncoding ?? raw
        return allowed.contains(jid) ? jid : nil
    }

    private static func parseHydrateRoute(from path: String) -> (jid: String, isPrimary: Bool)? {
        guard path.hasPrefix("/api/groups/"), path.hasSuffix("/hydrate") else { return nil }
        let inner = String(path.dropFirst("/api/groups/".count).dropLast("/hydrate".count))
        let parts = inner.components(separatedBy: "/sessions/")
        guard parts.count == 2 else { return nil }
        let jid = parts[0].removingPercentEncoding ?? parts[0]
        let sid = parts[1].removingPercentEncoding ?? parts[1]
        if jid == workspaceJid && sid == sessionId { return (jid, true) }
        if jid == secondaryWorkspaceJid && sid == secondarySessionId { return (jid, false) }
        return nil
    }

    /// Distinguishes genuine routing/JID/mutation bugs (hard-fail) from brand-new read-only
    /// GET endpoints added by unrelated feature PRs (soft signal).
    private static func isInvalidScopedRoute(method: String, path: String) -> Bool {
        if method != "GET" { return true }
        if path.hasPrefix("/api/groups/") {
            if knownGroupSuffixes.contains(where: { path.hasSuffix($0) }) {
                return true
            }
            let rest = path.dropFirst("/api/groups/".count)
            guard let slash = rest.firstIndex(of: "/") else { return true }
            let rawJid = String(rest[..<slash])
            let jid = rawJid.removingPercentEncoding ?? rawJid
            return !knownGroupJids.contains(jid)
        }
        if path.hasPrefix("/api/workspaces/") {
            if path.hasSuffix("/work-items") {
                return true
            }
            let rest = path.dropFirst("/api/workspaces/".count)
            guard let slash = rest.firstIndex(of: "/") else { return true }
            let rawJid = String(rest[..<slash])
            let jid = rawJid.removingPercentEncoding ?? rawJid
            return !knownWorkspaceJids.contains(jid)
        }
        return false
    }

    private static func sessionPayload(isPrimary: Bool) -> [String: Any] {
        [
            "id": isPrimary ? sessionId : secondarySessionId,
            "name": isPrimary ? "E2E 实时对话" : "第二工作区对话",
            "kind": "conversation",
            "status": "idle",
            "created_at": "2026-12-08T00:00:00.000Z",
        ]
    }

    func routeHTTP(conn: NWConnection, method: String, rawTarget: String, bodyData: Data) {
        let components = URLComponents(string: "http://127.0.0.1" + rawTarget)
        let path = components?.path ?? rawTarget
        let bodyJSON = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]

        switch (method, path) {
        case ("GET", "/api/auth/status"):
            lock.withLock { _probeRequestCount += 1 }
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["initialized": true, "deploymentMode": "self-hosted"])

        case ("GET", "/api/auth/passkey/apple-bridge"), ("GET", "/api/capabilities"):
            recordHandled(method, path, status: "404 Not Found")
            sendJSON(conn: conn, status: "404 Not Found", object: ["error": "not configured"])

        case ("POST", "/api/auth/login"):
            lock.withLock { _loginRequestCount += 1 }
            let username = (bodyJSON["username"] as? String) ?? ""
            let password = (bodyJSON["password"] as? String) ?? ""
            guard username == Self.expectedUsername && password == Self.expectedPassword else {
                recordHandled(method, path, status: "401 Unauthorized")
                sendJSON(conn: conn, status: "401 Unauthorized", object: ["error": "用户名或密码错误"])
                return
            }
            recordHandled(method, path, status: "200 OK")
            sendJSON(
                conn: conn,
                status: "200 OK",
                extraHeaders: ["Set-Cookie": "happyclaw_session=ui-e2e-session-token; Path=/; HttpOnly"],
                object: ["user": Self.testUserPayload, "session_token": "ui-e2e-session-token"]
            )

        case ("GET", "/api/auth/me"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["user": Self.testUserPayload])

        case ("POST", "/api/auth/logout"), ("GET", "/api/status"),
             ("POST", "/api/push/apns/register"), ("POST", "/api/push/apns/unregister"),
             ("POST", "/api/push/apns/live-activity"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "ok": true,
                "success": true,
                "session_tag": "0123456789abcdef",
                "privacy_epoch": 1,
                "hide_preview": true,
            ])

        case ("GET", "/api/push/apns/status"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "available": false,
                "mode": "unconfigured",
                "hide_preview": true,
                "global_hide_preview": false,
                "live_activity_supported": true,
                "protocol_version": 2,
                "device_count": 0,
                "devices": [],
            ])

        case ("PUT", "/api/push/apns/prefs"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "ok": true,
                "session_tag": "0123456789abcdef",
                "privacy_epoch": 1,
                "hide_preview": true,
                "global_hide_preview": false,
            ])

        case ("GET", "/api/push/apns/fleet"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "session_tag": "0123456789abcdef",
                "privacy_epoch": 1,
                "hide_preview": true,
            ])

        case ("GET", "/api/groups"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "groups": [
                    Self.workspaceJid: [
                        "jid": Self.workspaceJid,
                        "name": "E2E 主工作区",
                        "folder": "main",
                        "is_home": true,
                        "is_my_home": true,
                        "interaction_mode": "assistant",
                        "added_at": "2026-12-08T00:00:00.000Z",
                    ],
                    Self.secondaryWorkspaceJid: [
                        "jid": Self.secondaryWorkspaceJid,
                        "name": "E2E 项目工作区",
                        "folder": "project-2",
                        "is_home": false,
                        "is_my_home": false,
                        "interaction_mode": "assistant",
                        "added_at": "2026-12-07T00:00:00.000Z",
                    ],
                ],
                "sessions_by_group": [
                    Self.workspaceJid: [Self.sessionPayload(isPrimary: true)],
                    Self.secondaryWorkspaceJid: [Self.sessionPayload(isPrimary: false)],
                ],
                "sessions_page_by_group": [
                    Self.workspaceJid: ["total": 1, "limit": 50, "hasMore": false],
                    Self.secondaryWorkspaceJid: ["total": 1, "limit": 50, "hasMore": false],
                ],
            ])

        case ("GET", let p) where Self.parseHydrateRoute(from: p) != nil:
            let route = Self.parseHydrateRoute(from: p)
            let msgs: [[String: Any]] = lock.withLock {
                (route?.isPrimary == true) ? Array(persistedMessages) : Array(secondaryPersistedMessages)
            }
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "messages": msgs,
                "hasMore": false,
                "followUps": [],
                "contextUsage": ["usedTokens": 6400, "contextWindow": 200000, "percentage": 3.2],
            ])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/agents", allowed: Self.knownWorkspaceJids
        ) != nil:
            let jid = Self.extractValidatedJid(
                from: p, prefix: "/api/groups/", suffix: "/agents", allowed: Self.knownWorkspaceJids
            )
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "agents": [Self.sessionPayload(isPrimary: jid == Self.workspaceJid)],
            ])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/sessions", allowed: Self.knownWorkspaceJids
        ) != nil:
            let jid = Self.extractValidatedJid(
                from: p, prefix: "/api/groups/", suffix: "/sessions", allowed: Self.knownWorkspaceJids
            )
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "sessions": [Self.sessionPayload(isPrimary: jid == Self.workspaceJid)],
            ])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/messages", allowed: Self.knownGroupJids
        ) != nil:
            let jid = Self.extractValidatedJid(
                from: p, prefix: "/api/groups/", suffix: "/messages", allowed: Self.knownGroupJids
            )
            let isPrimary = (jid == Self.workspaceJid || jid == Self.runtimeJid)
            let msgs: [[String: Any]] = lock.withLock {
                isPrimary ? Array(persistedMessages.reversed()) : Array(secondaryPersistedMessages.reversed())
            }
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["messages": msgs, "hasMore": false])

        case ("POST", "/api/messages"):
            let content = (bodyJSON["content"] as? String) ?? ""
            let (msgId, runId, timestamp) = lock.withLock { () -> (String, String, String) in
                let idx = nextMessageCounter
                nextMessageCounter += 1
                _sentMessageContents.append(content)
                let userMsgId = "m-ui-e2e-user-\(idx)"
                let ts = String(format: "2026-12-08T01:%02d:10.000Z", min(idx, 59))
                persistedMessages.append([
                    "id": userMsgId,
                    "chat_jid": Self.runtimeJid,
                    "sender": "user-1",
                    "sender_name": "E2E Tester",
                    "content": content,
                    "timestamp": ts,
                    "is_from_me": false,
                ])
                return (userMsgId, "run-ui-e2e-\(idx)", ts)
            }
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "success": true,
                "messageId": msgId,
                "timestamp": timestamp,
                "disposition": "started",
                "runId": runId,
            ])
            scheduleLiveStreamingReply(runId: runId)

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/context-usage", allowed: Self.knownGroupJids
        ) != nil:
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "usedTokens": 6400, "contextWindow": 200000, "percentage": 3.2,
            ])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/files", allowed: Self.knownGroupJids
        ) != nil:
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["entries": []])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/model-options", allowed: Self.knownGroupJids
        ) != nil:
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["options": []])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/model-selection", allowed: Self.knownGroupJids
        ) != nil:
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "selectedModel": "claude-opus-4-6", "selectedEffort": "high", "options": [],
            ])

        case ("GET", "/api/audio/transcribe/status"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["configured": false])

        case ("GET", "/api/follow-ups"), ("GET", "/api/inbox"), ("GET", "/api/pending-inbox"), ("GET", "/api/work-items"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["items": []])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/workspaces/", suffix: "/work-items", allowed: Self.knownWorkspaceJids
        ) != nil:
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["items": []])

        case ("GET", "/api/skills"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["skills": []])

        case ("GET", "/api/agent-profiles"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["profiles": []])

        case ("GET", "/api/automations"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["automations": []])

        default:
            if Self.isInvalidScopedRoute(method: method, path: path) {
                recordInvalidRoute(method, path)
                sendJSON(conn: conn, status: "404 Not Found", object: [
                    "error": "invalid_route",
                    "method": method,
                    "path": path,
                ])
            } else {
                recordUnmappedRead(method, path)
                sendJSON(conn: conn, status: "404 Not Found", object: [
                    "error": "unmapped_read_route",
                    "method": method,
                    "path": path,
                ])
            }
        }
    }
}
