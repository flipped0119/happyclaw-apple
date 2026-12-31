import Foundation

public enum ConditionalFileFetchResult: Sendable, Equatable {
    case notModified(etag: String?)
    case notModifiedNoStore
    case modified(data: Data, etag: String?, contentType: String?)
    case modifiedNoStore(data: Data, contentType: String?)
}

public extension HappyClawAPIClient {
    func downloadWorkspaceFile(workspaceJid: String, sessionId: String? = nil, path: String,
                               ifNoneMatch: String?) async throws -> ConditionalFileFetchResult {
        let url = try workspaceDownloadURL(workspaceJid: workspaceJid, sessionId: sessionId, path: path)
        return try await fetchFile(url, ifNoneMatch: ifNoneMatch)
    }

    func previewWorkspaceFile(workspaceJid: String, sessionId: String? = nil, path: String,
                              ifNoneMatch: String? = nil) async throws -> ConditionalFileFetchResult {
        let url = try workspaceDownloadURL(workspaceJid: workspaceJid, sessionId: sessionId, path: path, preview: true)
        return try await fetchFile(url, ifNoneMatch: ifNoneMatch)
    }

    func fetchAttachmentRef(_ ref: String, ifNoneMatch: String? = nil) async throws -> ConditionalFileFetchResult {
        guard !ref.isEmpty, ref != ".", ref != "..", !ref.contains("/") else {
            throw HappyClawAPIError.validationFailed("Invalid attachment ref")
        }
        return try await fetchFile(baseURL.appending(path: "api/attachments").appending(component: ref), ifNoneMatch: ifNoneMatch)
    }

    private func fetchFile(_ url: URL, ifNoneMatch: String?) async throws -> ConditionalFileFetchResult {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        req.httpShouldHandleCookies = false
        if let token = currentSessionToken() { Self.applyAuthHeader(token: token, to: &req) }
        if let tag = ifNoneMatch?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty {
            req.setValue(tag, forHTTPHeaderField: "If-None-Match")
        }
        applyTraceParentIfEnabled(to: &req)
        let wire = try await Self.executeWireRequest(req, method: "GET", logTitle: "下载文件", transport: transport)
        let http = wire.http
        let tag = http.value(forHTTPHeaderField: "ETag")
        let noStore = Self.hasNoStoreCacheControl(http)
        switch http.statusCode {
        case 304: return noStore ? .notModifiedNoStore : .notModified(etag: tag)
        case 200..<300:
            let contentType = http.value(forHTTPHeaderField: "Content-Type")
            return noStore
                ? .modifiedNoStore(data: wire.data, contentType: contentType)
                : .modified(data: wire.data, etag: tag, contentType: contentType)
        case 401: throw HappyClawAPIError.unauthorized
        default:
            let parsed = Self.parseErrorEnvelope(data: wire.data, response: http, decoder: decoder)
            throw HappyClawAPIError.serverError(status: http.statusCode, message: parsed.message ?? "文件下载失败",
                code: parsed.code, retryAfter: parsed.retryAfter, extra: parsed.extra)
        }
    }

    private static func hasNoStoreCacheControl(_ http: HTTPURLResponse) -> Bool {
        guard let header = http.value(forHTTPHeaderField: "Cache-Control") else { return false }
        return header
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .contains("no-store")
    }
}
