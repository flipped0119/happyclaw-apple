import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import HappyClawSession

@MainActor
extension AccountSession {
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
    func requestActiveChatSnapshotIfNeeded() -> Task<Void, Never>? {
        guard !isClosed, let socket = wsClient, let jid = transportChatJid else { return nil }
        return taskScope.spawnKeyed("active-chat-snapshot") { [weak self] in
            guard let self, !Task.isCancelled, self.wsClient === socket, self.transportChatJid == jid,
                  !self.store.sharedData.interruptedSessionKeys.contains(jid) else { return }
            let needsSnapshot = self.store.sharedData.pendingStreamSnapshotSessionKeys.contains(jid)
                || !self.store.sharedData.streamingSessionKeys.contains(jid)
            guard needsSnapshot else { return }
            let address = SessionAddress.split(jid)
            if self.store.activeRunIdBySessionKey[jid] != nil || self.store.runnerStates[jid] == "running"
                || self.store.isSessionRunning(workspaceJid: address.workspaceJid, sessionId: address.sessionId ?? "") {
                await socket.requestStreamSnapshot(chatJid: jid)
            }
        }
    }

    var fileETagCache: FileETagDiskCache? {
        guard transports.persistsState else { return nil }
        let hash = descriptor.identity?.directoryName ?? store.identityNamespace
        guard !hash.isEmpty, hash != "signed-out" else { return nil }
        if let (current, cache) = fileCacheBinding, current == hash { return cache }
        let cache = FileETagDiskCache(accountHash: hash, baseDirectory: fileCacheBaseDirectory)
        fileCacheBinding = (hash, cache)
        return cache
    }

    private func cachedFile(_ components: [String], fetch: (HappyClawAPIClient, String?) async throws -> ConditionalFileFetchResult) async throws -> Data {
        guard !isClosed, let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let cache = fileETagCache
        let key = FileETagDiskCache.digest(try JSONEncoder().encode(components))
        let hit = await cache?.load(forKey: key)
        try Task.checkCancellation()
        guard !isClosed, client === apiClient else { throw CancellationError() }
        let result = try await fetch(client, hit?.etag)
        guard !isClosed, client === apiClient, fileETagCache === cache else { throw CancellationError() }
        switch result {
        case let .notModified(tag):
            guard let hit else { throw URLError(.badServerResponse) }
            await cache?.touch(forKey: key, etag: tag, expectedETag: hit.etag)
            try Task.checkCancellation()
            guard !isClosed, client === apiClient, fileETagCache === cache else { throw CancellationError() }
            return hit.data
        case let .modified(data, tag, type):
            if let tag, !tag.isEmpty {
                await cache?.store(key: key, etag: tag, contentType: type, data: data)
            } else {
                await cache?.remove(forKey: key)
            }
            try Task.checkCancellation()
            guard !isClosed, client === apiClient, fileETagCache === cache else { throw CancellationError() }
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
        if size == 0 {
            _ = try await client.uploadWorkspaceFile(workspaceJid: workspaceJid, fileName: filename, data: Data(),
                mimeType: mimeType, subpath: targetPath, sessionId: sessionId)
        } else {
            _ = try await client.uploadWorkspaceFileChunked(workspaceJid: workspaceJid, sessionId: sessionId,
                targetPath: targetPath, fileURL: fileURL, filename: filename, mimeType: mimeType, maxBytes: limit)
        }
    }
}
