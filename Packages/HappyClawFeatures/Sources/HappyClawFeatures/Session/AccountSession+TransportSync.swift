import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import HappyClawSession

@MainActor
extension AccountSession {
    func resetUserScopedTransportAndIconState() {
        iconEditEpoch &+= 1
        iconEdits.removeAll()
        let oldCache = fileCacheBinding?.1
        fileCacheBinding = nil
        if let oldCache {
            Task(priority: .utility) {
                await oldCache.clearAll()
            }
        }
    }

    func handleWebSocketConnected(resuming: Bool) {
        if !resuming {
            invalidateStreamSnapshotCompleteness()
        }
    }

    func handleWebSocketResumed(gap: Bool) {
        if gap {
            handleWebSocketSequenceGap()
        } else {
            requestActiveChatSnapshotIfNeeded()
        }
    }

    func handleWebSocketSequenceGap() {
        invalidateStreamSnapshotCompleteness()
        requestVisibleMissingSnapshotsIfNeeded()
    }

    func invalidateStreamSnapshotCompleteness() {
        let keys = store.sharedData.streamingSessionKeys.union(store.activeRunIdBySessionKey.keys)
        store.sharedData.pendingStreamSnapshotSessionKeys.formUnion(keys)
    }

    func handleActiveRunSnapshotApplied(
        runs: [ActiveRunEntry],
        previouslyActiveRunIds: [String: String],
        previouslyStreamingKeys: Set<String>
    ) {
        for run in runs {
            if previouslyActiveRunIds[run.chatJid] != run.runId || !previouslyStreamingKeys.contains(run.chatJid) {
                store.sharedData.pendingStreamSnapshotSessionKeys.insert(run.chatJid)
            }
        }
        // Reevaluate every visible chat (not only the last selected window) in case selection preceded `active_runs`.
        requestVisibleMissingSnapshotsIfNeeded()
    }

    func selectTransportChat(_ jid: String?) {
        transportChatJid = jid
        syncChatSelection()
    }

    @discardableResult
    func syncChatSelection() -> Task<Void, Never>? {
        guard !isClosed, let socket = wsClient else { return nil }
        let jid = transportChatJid
        return taskScope.spawnKeyed("active-chat") { [weak self] in
            guard let self, self.wsClient === socket, self.transportChatJid == jid else { return }
            await socket.setActiveChatJid(jid)
            guard !Task.isCancelled, self.wsClient === socket, self.transportChatJid == jid else { return }
            await self.requestActiveChatSnapshotIfNeeded()?.value
        }
    }

    @discardableResult
    func requestVisibleMissingSnapshotsIfNeeded() -> Task<Void, Never>? {
        guard !isClosed, let socket = wsClient else { return nil }
        var targets = store.appEnvironment?.sceneRegistry.visibleSessionKeys ?? []
        if let active = transportChatJid { targets.insert(active) }
        guard !targets.isEmpty else { return nil }
        let ordered = targets.sorted()
        return taskScope.spawnKeyed("visible-chat-snapshots") { [weak self] in
            guard let self, !Task.isCancelled, self.wsClient === socket else { return }
            for jid in ordered {
                guard !Task.isCancelled, self.wsClient === socket else { return }
                await self.requestStreamSnapshotIfNeeded(for: jid, on: socket)
            }
        }
    }

    @discardableResult
    func requestActiveChatSnapshotIfNeeded() -> Task<Void, Never>? {
        guard !isClosed, let socket = wsClient, let jid = transportChatJid else { return nil }
        return taskScope.spawnKeyed("active-chat-snapshot") { [weak self] in
            guard let self, !Task.isCancelled, self.wsClient === socket, self.transportChatJid == jid else { return }
            await self.requestStreamSnapshotIfNeeded(for: jid, on: socket)
        }
    }

    private func requestStreamSnapshotIfNeeded(for jid: String, on socket: HappyClawWebSocketClient) async {
        guard !self.store.sharedData.interruptedSessionKeys.contains(jid) else { return }
        let needsSnapshot = self.store.sharedData.pendingStreamSnapshotSessionKeys.contains(jid)
            || !self.store.sharedData.streamingSessionKeys.contains(jid)
        guard needsSnapshot else { return }
        let address = SessionAddress.split(jid)
        if self.store.activeRunIdBySessionKey[jid] != nil || self.store.runnerStates[jid] == "running"
            || self.store.isSessionRunning(workspaceJid: address.workspaceJid, sessionId: address.sessionId ?? "") {
            // Preserve the earliest outstanding request fence so overlapping requests cannot
            // evaluate an earlier response against a newer timestamp and clobber live updates.
            if self.store.sharedData.streamSnapshotRequestedAtBySessionKey[jid] == nil {
                self.store.sharedData.streamSnapshotRequestedAtBySessionKey[jid] = self.store.now()
            }
            await socket.requestStreamSnapshot(chatJid: jid)
        }
    }

    var fileETagCache: FileETagDiskCache? {
        guard transports.persistsState else { return nil }
        let baseHash = descriptor.identity?.directoryName ?? store.identityNamespace
        guard !baseHash.isEmpty, baseHash != "signed-out" else { return nil }
        let userPart = store.currentUser?.id ?? store.sharedData.cachedAccountUserId ?? ""
        let cacheKey = userPart.isEmpty
            ? baseHash
            : "\(baseHash)-\(FileETagDiskCache.digest(Data(userPart.utf8)).prefix(16))"
        if let (current, cache) = fileCacheBinding, current == cacheKey { return cache }
        let cache = FileETagDiskCache(accountHash: cacheKey, baseDirectory: fileCacheBaseDirectory)
        fileCacheBinding = (cacheKey, cache)
        return cache
    }

    private func cachedFile(_ components: [String], fetch: (HappyClawAPIClient, String?) async throws -> ConditionalFileFetchResult) async throws -> Data {
        guard !isClosed, let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let userEpoch = store.sharedData.messageCacheUserEpoch
        let cache = fileETagCache
        let key = FileETagDiskCache.digest(try JSONEncoder().encode(components))
        let hit = await cache?.load(forKey: key)
        try Task.checkCancellation()
        guard !isClosed, client === apiClient, store.sharedData.messageCacheUserEpoch == userEpoch,
              fileETagCache === cache else { throw CancellationError() }
        let result = try await fetch(client, hit?.etag)
        try Task.checkCancellation()
        guard !isClosed, client === apiClient, store.sharedData.messageCacheUserEpoch == userEpoch,
              fileETagCache === cache else { throw CancellationError() }
        switch result {
        case let .notModified(tag):
            guard let hit else { throw URLError(.badServerResponse) }
            await cache?.touch(forKey: key, etag: tag, expectedETag: hit.etag)
            try Task.checkCancellation()
            guard !isClosed, client === apiClient, store.sharedData.messageCacheUserEpoch == userEpoch,
                  fileETagCache === cache else { throw CancellationError() }
            return hit.data
        case let .modified(data, tag, type):
            if let tag, !tag.isEmpty {
                await cache?.store(key: key, etag: tag, contentType: type, data: data)
            } else {
                await cache?.remove(forKey: key)
            }
            try Task.checkCancellation()
            guard !isClosed, client === apiClient, store.sharedData.messageCacheUserEpoch == userEpoch,
                  fileETagCache === cache else { throw CancellationError() }
            return data
        }
    }

    public func downloadWorkspaceFileCached(workspaceJid: String, sessionId: String? = nil, path: String) async throws -> Data {
        try await cachedFile(["download", workspaceJid, sessionId ?? "", path]) { client, tag in
            try await client.downloadWorkspaceFile(workspaceJid: workspaceJid, sessionId: sessionId, path: path, ifNoneMatch: tag)
        }
    }

    public func previewWorkspaceFileCached(workspaceJid: String, sessionId: String? = nil, path: String) async throws -> Data {
        try await cachedFile(["preview", workspaceJid, sessionId ?? "", path]) { client, tag in
            try await client.previewWorkspaceFile(workspaceJid: workspaceJid, sessionId: sessionId, path: path, ifNoneMatch: tag)
        }
    }

    public func fetchAttachmentRefCached(_ ref: String) async throws -> Data {
        try await cachedFile(["attachment", ref]) { client, tag in
            try await client.fetchAttachmentRef(ref, ifNoneMatch: tag)
        }
    }

    func readReviewText(_ target: WorkspaceReviewTarget) async -> String? {
        if target.attachmentRef == nil, WorkspaceFileKind.isEditable(target.path) {
            return await store.readReviewText(target)
        }
        return await store.reviewRequest(target) {
            let data: Data
            if let ref = target.attachmentRef {
                data = try await fetchAttachmentRefCached(ref)
            } else {
                do {
                    data = try await previewWorkspaceFileCached(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path)
                } catch let error as HappyClawAPIError where error.statusCode == 404 || error.statusCode == 405 {
                    data = try await downloadWorkspaceFileCached(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path)
                }
            }
            guard data.count <= 512 * 1024, let text = String(data: data, encoding: .utf8) else {
                throw HappyClawAPIError.decodingError("文件过大或不是 UTF-8 文本，请下载后查看")
            }
            return text
        }
    }

    func downloadReviewFile(_ target: WorkspaceReviewTarget) async -> URL? {
        await store.reviewRequest(target) {
            let data: Data
            if let ref = target.attachmentRef {
                data = try await fetchAttachmentRefCached(ref)
            } else {
                data = try await downloadWorkspaceFileCached(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path)
            }
            guard !isClosed, store.reviewIsCurrent(target) else { throw CancellationError() }
            let name = target.downloadFileName
            return try await OffMainWork.run(priority: .userInitiated) { try ShareFiles.write(data, name: name) }
        }
    }

    func uploadWorkspaceFile(workspaceJid: String, sessionId: String?, targetPath: String, fileURL: URL,
                             filename: String, mimeType: String, limit: Int) async throws {
        guard !isClosed, let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
        let size = try await OffMainWork.run(priority: .userInitiated) {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize { return size }
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            guard let size = attributes[.size] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
            return size.intValue
        }
        if size > limit {
            throw HappyClawAPIError.serverError(status: 413, message: "文件超过 50 MB 上限，请压缩后再上传", code: "FILE_TOO_LARGE")
        }
        guard !isClosed, client === apiClient else { throw CancellationError() }
        // Always open the file through the actual-byte upload path (even when cached metadata reports 0)
        // so file-provider size drift or post-stat growth is validated against real file bytes.
        _ = try await client.uploadWorkspaceFileChunked(workspaceJid: workspaceJid, sessionId: sessionId,
            targetPath: targetPath, fileURL: fileURL, filename: filename, mimeType: mimeType, maxBytes: limit)
    }
}
