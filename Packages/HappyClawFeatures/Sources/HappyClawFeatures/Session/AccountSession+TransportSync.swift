import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import HappyClawSession

@MainActor
extension AccountSession {
    func fileCacheAccountHash(forUserId userId: String?) -> String? {
        guard transports.persistsState else { return nil }
        let baseHash = descriptor.identity?.directoryName ?? store.identityNamespace
        guard !baseHash.isEmpty, baseHash != "signed-out" else { return nil }
        let userPart = userId ?? ""
        return userPart.isEmpty
            ? baseHash
            : "\(baseHash)-\(FileETagDiskCache.digest(Data(userPart.utf8)).prefix(16))"
    }

    func syncMarkdownRemoteDiskCache(userId: String?) {
        guard let hash = fileCacheAccountHash(forUserId: userId) else {
            markdownImageStore.bindRemoteDiskCache(nil)
            return
        }
        let expectedSafeHash = hash.count == 64 && hash.allSatisfy(\.isHexDigit)
            ? hash
            : FileETagDiskCache.digest(Data(hash.utf8))
        if let existing = markdownImageStore.boundRemoteDiskCache,
           existing.accountHash == expectedSafeHash,
           existing.baseDirectory == fileCacheBaseDirectory {
            return
        }
        let diskCache = HCRemoteImageDiskCache(accountHash: hash, baseDirectory: fileCacheBaseDirectory)
        markdownImageStore.bindRemoteDiskCache(diskCache)
        taskScope.spawnKeyed("remote-image-disk-warm") {
            await OffMainWork.run(priority: .utility) {
                diskCache.warmIndex()
            }
        }
    }

    func resetUserScopedTransportAndIconState(previousUserId: String? = nil) {
        iconEditEpoch &+= 1
        iconEdits.removeAll()
        let oldRemoteDiskCache = markdownImageStore.boundRemoteDiskCache
        markdownImageStore.resetAll()
        markdownImageStore.bindRemoteDiskCache(nil)
        var remoteCachesToClear: [HCRemoteImageDiskCache] = []
        if let oldRemoteDiskCache { remoteCachesToClear.append(oldRemoteDiskCache) }
        if let priorHash = fileCacheAccountHash(forUserId: previousUserId) {
            let priorCache = HCRemoteImageDiskCache(accountHash: priorHash, baseDirectory: fileCacheBaseDirectory)
            if priorCache.accountHash != oldRemoteDiskCache?.accountHash {
                remoteCachesToClear.append(priorCache)
            }
        }
        if !remoteCachesToClear.isEmpty {
            Task(priority: .utility) {
                for cache in remoteCachesToClear {
                    cache.removeAll()
                }
            }
        }
        transportChatJid = nil
        store.sharedData.pendingStreamSnapshotSessionKeys.removeAll()
        store.sharedData.streamSnapshotFencesBySessionKey.removeAll()
        taskScope.cancel(key: "active-chat")
        taskScope.cancel(key: "active-chat-snapshot")
        taskScope.cancel(key: "visible-chat-snapshots")
        if let socket = wsClient {
            _ = taskScope.spawnKeyed("active-chat") { [weak self] in
                guard let self, !self.isClosed, self.wsClient === socket, self.transportChatJid == nil else { return }
                await socket.setActiveChatJid(nil)
            }
        }
        let oldBound = fileCacheBinding
        fileCacheBinding = nil
        var cachesToClear: [FileETagDiskCache] = []
        if let oldBound { cachesToClear.append(oldBound.1) }
        if let priorHash = fileCacheAccountHash(forUserId: previousUserId),
           oldBound?.0 != priorHash {
            cachesToClear.append(FileETagDiskCache(accountHash: priorHash, baseDirectory: fileCacheBaseDirectory))
        }
        if !cachesToClear.isEmpty {
            Task(priority: .utility) {
                for cache in cachesToClear {
                    await cache.clearAll()
                }
            }
        }
    }

    func handleWebSocketConnected(resuming: Bool) {
        store.sharedData.activeWebSocketConnectionToken = UUID()
        store.sharedData.streamSnapshotFencesBySessionKey.removeAll()
        if !resuming {
            invalidateStreamSnapshotCompleteness()
        }
    }

    func handleWebSocketDisconnected() {
        store.sharedData.activeWebSocketConnectionToken = UUID()
        store.sharedData.streamSnapshotFencesBySessionKey.removeAll()
    }

    func handleWebSocketResumed(gap: Bool) {
        if gap {
            handleWebSocketSequenceGap()
        } else {
            // Reevaluate all visible pending chats (not only the last selected window) in case
            // snapshot control frames were dropped while disconnected.
            requestVisibleMissingSnapshotsIfNeeded()
        }
    }

    func handleWebSocketSequenceGap() {
        // Bump invalidation generation while keeping pre-gap FIFO fences so a late pre-gap response
        // pops its own earlier timestamp and does NOT clear pending recovery for hidden chats.
        store.sharedData.streamSnapshotInvalidationGen &+= 1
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
                store.sharedData.streamSnapshotFencesBySessionKey.removeValue(forKey: run.chatJid)
            }
        }
        // Reevaluate every visible chat (not only the last selected window) in case selection preceded `active_runs`.
        requestVisibleMissingSnapshotsIfNeeded()
    }

    func consumeStreamSnapshotFence(for chatJid: String, runId: String?) -> (requestedAt: Date?, satisfiesLatestInvalidation: Bool) {
        guard var queue = store.sharedData.streamSnapshotFencesBySessionKey[chatJid], !queue.isEmpty else {
            return (store.sharedData.lastWebSocketConnectedAt, true)
        }
        let currentConn = store.sharedData.activeWebSocketConnectionToken
        let currentGen = store.sharedData.streamSnapshotInvalidationGen
        // Discard fences from stale connections or different runs; pop the oldest matching FIFO entry.
        while !queue.isEmpty {
            let entry = queue.removeFirst()
            let runMatches = entry.runId == nil || runId == nil || entry.runId == runId
            if entry.connectionToken == currentConn && runMatches {
                if queue.isEmpty {
                    store.sharedData.streamSnapshotFencesBySessionKey.removeValue(forKey: chatJid)
                } else {
                    store.sharedData.streamSnapshotFencesBySessionKey[chatJid] = queue
                }
                let satisfied = entry.invalidationGen >= currentGen
                // If an older pre-gap response freed capacity while a newer invalidation is still pending
                // and no post-gap request is already queued for this visible chat, dispatch recovery now.
                if !satisfied, queue.allSatisfy({ $0.invalidationGen < currentGen }) {
                    requestVisibleMissingSnapshotsIfNeeded()
                }
                return (entry.requestedAt, satisfied)
            }
        }
        store.sharedData.streamSnapshotFencesBySessionKey.removeValue(forKey: chatJid)
        return (store.sharedData.lastWebSocketConnectedAt, true)
    }

    func reconcileTransportVisibility(activatedKey: String?, registry: SceneRegistry) {
        guard !isClosed else { return }
        let visible = registry.visibleSessionKeys
        if let activatedKey {
            selectTransportChat(activatedKey)
            requestVisibleMissingSnapshotsIfNeeded()
        } else if let active = transportChatJid, !visible.contains(active) {
            selectTransportChat(visible.first)
        }
    }

    func loadOriginalAttachmentBytes(
        chatJid: String, messageId: String, index: Int, attachment: MessageAttachment,
        expectedUserEpoch: UInt64? = nil
    ) async -> Data? {
        await loadOriginalAttachmentBytesWithPolicy(
            chatJid: chatJid, messageId: messageId, index: index,
            attachment: attachment, expectedUserEpoch: expectedUserEpoch
        )?.data
    }

    func loadOriginalAttachmentBytesWithPolicy(
        chatJid: String, messageId: String, index: Int, attachment: MessageAttachment,
        expectedUserEpoch: UInt64? = nil
    ) async -> (data: Data, cacheable: Bool)? {
        let scope = taskScope
        let userEpoch = expectedUserEpoch ?? store.sharedData.messageCacheUserEpoch
        let initialClient = apiClient
        func isSameIdentity() -> Bool {
            !isClosed && scope.isActive && !Task.isCancelled
                && store.sharedData.messageCacheUserEpoch == userEpoch
                && apiClient === initialClient
        }
        guard isSameIdentity() else { return nil }
        if let ref = attachment.ref {
            do {
                let fetched = try await fetchAttachmentRefCachedWithPolicy(ref)
                guard isSameIdentity() else { return nil }
                if !fetched.data.isEmpty { return fetched }
            } catch {
                guard isSameIdentity() else { return nil }
            }
        }
        guard attachment.hasOriginal == true, isSameIdentity() else { return nil }
        guard let bytes = await store.loadOriginalAttachment(chatJid: chatJid, messageId: messageId, index: index) else {
            return nil
        }
        guard isSameIdentity() else { return nil }
        return (bytes, true)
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

    private func requestStreamSnapshotIfNeeded(
        for jid: String,
        on socket: HappyClawWebSocketClient,
        allowRetry: Bool = true
    ) async {
        guard !self.store.sharedData.interruptedSessionKeys.contains(jid) else { return }
        let needsSnapshot = self.store.sharedData.pendingStreamSnapshotSessionKeys.contains(jid)
            || !self.store.sharedData.streamingSessionKeys.contains(jid)
        guard needsSnapshot else { return }
        let address = SessionAddress.split(jid)
        let activeRunId = self.store.activeRunIdBySessionKey[jid]
        if activeRunId != nil || self.store.runnerStates[jid] == "running"
            || self.store.isSessionRunning(workspaceJid: address.workspaceJid, sessionId: address.sessionId ?? "") {
            let currentConn = self.store.sharedData.activeWebSocketConnectionToken
            let currentGen = self.store.sharedData.streamSnapshotInvalidationGen
            let now = self.store.now()
            var queue = (self.store.sharedData.streamSnapshotFencesBySessionKey[jid] ?? []).filter {
                $0.connectionToken == currentConn
                    && $0.runId == activeRunId
                    && now.timeIntervalSince($0.requestedAt) < 15
            }
            // Enforce a hard bound across all invalidation generations; expired/unanswered requests
            // prune after 15s and drained capacity dispatches deferred post-gap recovery automatically.
            if queue.count >= 8 {
                self.store.sharedData.streamSnapshotFencesBySessionKey[jid] = queue
                return
            }
            let fenceId = UUID()
            queue.append((id: fenceId, requestedAt: now, connectionToken: currentConn, runId: activeRunId, invalidationGen: currentGen))
            self.store.sharedData.streamSnapshotFencesBySessionKey[jid] = queue
            let sent = await socket.requestStreamSnapshot(chatJid: jid)
            if !sent {
                if var latest = self.store.sharedData.streamSnapshotFencesBySessionKey[jid] {
                    latest.removeAll { $0.id == fenceId }
                    if latest.isEmpty {
                        self.store.sharedData.streamSnapshotFencesBySessionKey.removeValue(forKey: jid)
                    } else {
                        self.store.sharedData.streamSnapshotFencesBySessionKey[jid] = latest
                    }
                }
                if allowRetry {
                    self.scheduleSnapshotRequestRetry(for: jid, on: socket, connectionToken: currentConn, runId: activeRunId)
                }
            }
        }
    }

    private func scheduleSnapshotRequestRetry(
        for jid: String,
        on socket: HappyClawWebSocketClient,
        connectionToken: UUID,
        runId: String?
    ) {
        _ = taskScope.spawnKeyed("snapshot-retry:\(jid)") { [weak self] in
            for attempt in 1...2 {
                try? await Task.sleep(for: .milliseconds(150 * attempt))
                guard let self, !Task.isCancelled, !self.isClosed, self.wsClient === socket,
                      self.store.sharedData.activeWebSocketConnectionToken == connectionToken,
                      self.store.activeRunIdBySessionKey[jid] == runId,
                      self.store.sharedData.pendingStreamSnapshotSessionKeys.contains(jid)
                        || !self.store.sharedData.streamingSessionKeys.contains(jid) else { return }
                let visible = self.store.appEnvironment?.sceneRegistry.visibleSessionKeys ?? []
                guard visible.contains(jid) || self.transportChatJid == jid else { return }
                await self.requestStreamSnapshotIfNeeded(for: jid, on: socket, allowRetry: false)
                if self.store.sharedData.streamSnapshotFencesBySessionKey[jid]?.isEmpty == false {
                    return
                }
            }
        }
    }

    var fileETagCache: FileETagDiskCache? {
        let userPart = store.currentUser?.id ?? store.sharedData.cachedAccountUserId
        guard let cacheKey = fileCacheAccountHash(forUserId: userPart) else { return nil }
        if let (current, cache) = fileCacheBinding, current == cacheKey { return cache }
        let cache = FileETagDiskCache(accountHash: cacheKey, baseDirectory: fileCacheBaseDirectory)
        fileCacheBinding = (cacheKey, cache)
        return cache
    }

    private func cachedFileWithPolicy(
        _ components: [String],
        fetch: (HappyClawAPIClient, String?) async throws -> ConditionalFileFetchResult
    ) async throws -> (data: Data, cacheable: Bool) {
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
            return (hit.data, true)
        case .notModifiedNoStore:
            guard let hit else { throw URLError(.badServerResponse) }
            await cache?.remove(forKey: key)
            try Task.checkCancellation()
            guard !isClosed, client === apiClient, store.sharedData.messageCacheUserEpoch == userEpoch,
                  fileETagCache === cache else { throw CancellationError() }
            return (hit.data, false)
        case let .modifiedNoStore(data, _):
            await cache?.remove(forKey: key)
            try Task.checkCancellation()
            guard !isClosed, client === apiClient, store.sharedData.messageCacheUserEpoch == userEpoch,
                  fileETagCache === cache else { throw CancellationError() }
            return (data, false)
        case let .modified(data, tag, type):
            if let tag, !tag.isEmpty {
                await cache?.store(key: key, etag: tag, contentType: type, data: data)
            } else {
                await cache?.remove(forKey: key)
            }
            try Task.checkCancellation()
            guard !isClosed, client === apiClient, store.sharedData.messageCacheUserEpoch == userEpoch,
                  fileETagCache === cache else { throw CancellationError() }
            return (data, true)
        }
    }

    private func cachedFile(_ components: [String], fetch: (HappyClawAPIClient, String?) async throws -> ConditionalFileFetchResult) async throws -> Data {
        try await cachedFileWithPolicy(components, fetch: fetch).data
    }

    public func downloadWorkspaceFileCachedWithPolicy(
        workspaceJid: String, sessionId: String? = nil, path: String
    ) async throws -> (data: Data, cacheable: Bool) {
        try await cachedFileWithPolicy(["download", workspaceJid, sessionId ?? "", path]) { client, tag in
            try await client.downloadWorkspaceFile(workspaceJid: workspaceJid, sessionId: sessionId, path: path, ifNoneMatch: tag)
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

    public func fetchAttachmentRefCachedWithPolicy(_ ref: String) async throws -> (data: Data, cacheable: Bool) {
        try await cachedFileWithPolicy(["attachment", ref]) { client, tag in
            try await client.fetchAttachmentRef(ref, ifNoneMatch: tag)
        }
    }

    public func fetchAttachmentRefCached(_ ref: String) async throws -> Data {
        try await fetchAttachmentRefCachedWithPolicy(ref).data
    }

    func readReviewText(_ target: WorkspaceReviewTarget) async -> String? {
        if target.attachmentRef == nil, WorkspaceFileKind.isEditable(target.path) {
            return await store.readReviewText(target)
        }
        let userEpoch = store.sharedData.messageCacheUserEpoch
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
            guard !isClosed, store.reviewIsCurrent(target),
                  store.sharedData.messageCacheUserEpoch == userEpoch else { throw CancellationError() }
            guard data.count <= 512 * 1024, let text = String(data: data, encoding: .utf8) else {
                throw HappyClawAPIError.decodingError("文件过大或不是 UTF-8 文本，请下载后查看")
            }
            return text
        }
    }

    func downloadReviewFile(_ target: WorkspaceReviewTarget) async -> URL? {
        let userEpoch = store.sharedData.messageCacheUserEpoch
        return await store.reviewRequest(target) {
            let data: Data
            if let ref = target.attachmentRef {
                data = try await fetchAttachmentRefCached(ref)
            } else {
                data = try await downloadWorkspaceFileCached(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path)
            }
            guard !isClosed, store.reviewIsCurrent(target),
                  store.sharedData.messageCacheUserEpoch == userEpoch else { throw CancellationError() }
            let name = target.downloadFileName
            let exportedURL = try await OffMainWork.run(priority: .userInitiated) { try ShareFiles.write(data, name: name) }
            guard !isClosed, store.reviewIsCurrent(target),
                  store.sharedData.messageCacheUserEpoch == userEpoch else {
                try? FileManager.default.removeItem(at: exportedURL)
                throw CancellationError()
            }
            return exportedURL
        }
    }

    func uploadWorkspaceFile(workspaceJid: String, sessionId: String?, targetPath: String, fileURL: URL,
                             filename: String, mimeType: String, limit: Int) async throws {
        guard !isClosed, taskScope.isActive, let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let userEpoch = store.sharedData.messageCacheUserEpoch
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }

        var uploadError: (any Error)?
        var uploadCompleted = false
        let scopedTask = taskScope.spawn { [weak self] in
            do {
                let size = try await OffMainWork.run(priority: .userInitiated) {
                    if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize { return size }
                    let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
                    guard let size = attributes[.size] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
                    return size.intValue
                }
                if size > limit {
                    throw HappyClawAPIError.serverError(status: 413, message: "文件超过 50 MB 上限，请压缩后再上传", code: "FILE_TOO_LARGE")
                }
                let verifyIdentity: @Sendable () async throws -> Void = { @MainActor [weak self] in
                    guard let self, !self.isClosed, self.taskScope.isActive, !Task.isCancelled,
                          self.apiClient === client, self.store.sharedData.messageCacheUserEpoch == userEpoch else {
                        throw CancellationError()
                    }
                }
                try await verifyIdentity()
                // Always open the file through the actual-byte upload path (even when cached metadata reports 0)
                // so file-provider size drift or post-stat growth is validated against real file bytes.
                _ = try await client.uploadWorkspaceFileChunked(
                    workspaceJid: workspaceJid, sessionId: sessionId,
                    targetPath: targetPath, fileURL: fileURL, filename: filename,
                    mimeType: mimeType, maxBytes: limit, beforeStep: verifyIdentity
                )
                uploadCompleted = true
            } catch {
                uploadError = error
            }
        }
        await withTaskCancellationHandler {
            await scopedTask.value
        } onCancel: {
            scopedTask.cancel()
        }
        if let uploadError { throw uploadError }
        guard uploadCompleted, !Task.isCancelled, !isClosed, taskScope.isActive,
              apiClient === client, store.sharedData.messageCacheUserEpoch == userEpoch else {
            throw CancellationError()
        }
    }
}
