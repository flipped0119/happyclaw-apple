import Foundation

extension HappyClawWebSocketClient {
    static func normalizedActiveChatJid(_ value: String?) -> String? {
        guard let jid = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !jid.isEmpty, jid.count <= 512 else { return nil }
        return jid
    }

    public func setActiveChatJid(_ chatJid: String?) async {
        let jid = Self.normalizedActiveChatJid(chatJid)
        let alreadySynced = activeChatJid == jid
            && (!isTransportConnected || (hasSentActiveChatOnCurrentConnection && sentActiveChatJid == jid))
        guard !alreadySynced else { return }
        activeChatJid = jid
        await deliverActiveChatWithRetry(desired: jid, connectionGen: activeConnectionGeneration)
    }

    func deliverActiveChatWithRetry(desired: String?, connectionGen: UInt64) async {
        activeChatRetryTask?.cancel()
        activeChatRetryTask = nil
        guard isTransportConnected, activeConnectionGeneration == connectionGen, activeChatJid == desired else { return }
        if await sendChatControl("set_active_chat", jid: desired) {
            if activeConnectionGeneration == connectionGen, activeChatJid == desired {
                sentActiveChatJid = desired
                hasSentActiveChatOnCurrentConnection = true
            }
            return
        }
        guard activeConnectionGeneration == connectionGen, activeChatJid == desired else { return }
        hasSentActiveChatOnCurrentConnection = false
        sentActiveChatJid = nil
        // Schedule bounded automatic retries on the surviving connection so a transient control
        // send failure recovers without requiring a manual reselection.
        activeChatRetryTask = Task {
            for attempt in 1...2 {
                try? await Task.sleep(for: .milliseconds(150 * attempt))
                guard !Task.isCancelled else { return }
                guard self.isTransportConnected,
                      self.activeConnectionGeneration == connectionGen,
                      self.activeChatJid == desired,
                      !(self.hasSentActiveChatOnCurrentConnection && self.sentActiveChatJid == desired) else { return }
                if await self.sendChatControl("set_active_chat", jid: desired) {
                    if self.activeConnectionGeneration == connectionGen, self.activeChatJid == desired {
                        self.sentActiveChatJid = desired
                        self.hasSentActiveChatOnCurrentConnection = true
                    }
                    return
                }
            }
        }
    }

    @discardableResult
    public func requestStreamSnapshot(chatJid: String) async -> Bool {
        guard let jid = Self.normalizedActiveChatJid(chatJid) else { return false }
        return await sendChatControl("request_stream_snapshot", jid: jid)
    }

    @discardableResult
    func sendChatControl(_ type: String, jid: String?) async -> Bool {
        guard isTransportConnected, let activeTransport else { return false }
        let frame: [String: Any] = ["type": type, "chatJid": jid as Any? ?? NSNull()]
        guard JSONSerialization.isValidJSONObject(frame),
              let data = try? JSONSerialization.data(withJSONObject: frame) else { return false }
        do {
            try await activeTransport.sendText(String(decoding: data, as: UTF8.self))
            return true
        } catch {
            return false
        }
    }

    func makeWebSocketURL() -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        case "wss", "ws": break
        default: return nil
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + "/ws"
        var items = components.queryItems ?? []
        if let deviceId, !deviceId.isEmpty {
            items.append(URLQueryItem(name: "device_id", value: deviceId))
        }
        // Upstream HappyClaw requires `resume=1` on the initial connect so the server opens a
        // per-user resume stream and stamps `seq` + `ws_resume_ack` (and enables permessage-deflate);
        // reconnects additionally send `afterSeq` and (when known) `streamId`.
        items.append(URLQueryItem(name: "resume", value: "1"))
        if lastReceivedSeq > 0 {
            items.append(URLQueryItem(name: "afterSeq", value: String(lastReceivedSeq)))
            if let lastStreamId {
                items.append(URLQueryItem(name: "streamId", value: lastStreamId))
            }
        }
        if let activeChatJid {
            items.append(URLQueryItem(name: "activeChatJid", value: activeChatJid))
        }
        components.queryItems = items
        return components.url
    }
}
