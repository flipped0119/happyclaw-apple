import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// Account-scoped loader and bounded byte cache for images referenced from Markdown
/// (owned by `AccountSession`, so cached bytes never outlive or cross accounts).
@MainActor
final class MarkdownImageStore {
    nonisolated static let byteLimit = 25 * 1024 * 1024

    /// Where a workspace-relative image path is resolved: the session the message belongs to.
    struct WorkspaceContext {
        let client: HappyClawAPIClient
        let workspaceJid: String
        let sessionId: String?
    }

    private let cache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 60
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    /// Workspace bytes are cached briefly so scrolling a row back into view does not refetch,
    /// yet a file the agent overwrites shows up again within `workspaceTTL`.
    static let workspaceTTL: TimeInterval = 60
    private var workspaceFetchedAt: [String: Date] = [:]

    private func pruneWorkspaceStamps(now: Date) {
        workspaceFetchedAt = workspaceFetchedAt.filter { now.timeIntervalSince($0.value) < Self.workspaceTTL }
    }

    /// Last decoded image per rendered slot (session + source), so a recycled row restores its
    /// bitmap synchronously instead of flashing the placeholder and changing height.
    final class Decoded {
        let data: Data
        let bitmap: ChatBitmap
        init(data: Data, bitmap: ChatBitmap) { self.data = data; self.bitmap = bitmap }
    }
    private let decodedCache: NSCache<NSString, Decoded> = {
        let cache = NSCache<NSString, Decoded>()
        cache.countLimit = 60
        // Each entry holds source bytes plus a bitmap of up to 2048px (~16MB): bound by memory, not count.
        cache.totalCostLimit = 128 * 1024 * 1024
        return cache
    }()
    func decoded(forKey key: String) -> Decoded? { decodedCache.object(forKey: key as NSString) }
    func storeDecoded(_ decoded: Decoded, forKey key: String) {
        let cost = decoded.data.count + decoded.bitmap.cgImage.bytesPerRow * decoded.bitmap.cgImage.height
        decodedCache.setObject(decoded, forKey: key as NSString, cost: cost)
    }

    func cachedData(forKey key: String) -> Data? { cache.object(forKey: key as NSString) as Data? }

    /// Delegate for one anonymous remote fetch: appends body chunks as they arrive, cancels the
    /// task once the declared or received size passes `byteLimit`, and refuses any redirect that
    /// leaves https so an https link cannot be bounced to cleartext.
    private final class RemoteFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var continuation: CheckedContinuation<Data?, Never>?
        private var finished = false
        private var redirects = 0

        func run(_ request: URLRequest) async -> Data? {
            // Remote images never share the account transport: an ephemeral, cookie-less session
            // with no auth middleware, so an attacker-chosen host cannot receive credentials.
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.urlCache = nil
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            let task = session.dataTask(with: request)
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    lock.withLock { self.continuation = continuation }
                    task.resume()
                }
            } onCancel: { task.cancel() }
        }

        private func finish(_ result: Data?) {
            let continuation: CheckedContinuation<Data?, Never>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(returning: result)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard MarkdownImageStore.acceptsRemoteResponse(response) else {
                completionHandler(.cancel); finish(nil); return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            let tooLarge = lock.withLock {
                data.append(chunk)
                return data.count > MarkdownImageStore.byteLimit
            }
            if tooLarge { dataTask.cancel(); finish(nil) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            let count = lock.withLock { redirects += 1; return redirects }
            completionHandler(MarkdownImageStore.allowsRemoteRedirect(to: request.url, count: count) ? request : nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            finish(error == nil ? lock.withLock { data } : nil)
        }
    }

    /// Whether a remote image response may be read: https, 2xx, `image/*`, within `byteLimit`.
    /// Content-Type is advisory (ImageIO decoding in the view is the real gate); a length of -1
    /// (chunked / unknown) is allowed because the streaming cap still applies.
    nonisolated static func acceptsRemoteResponse(_ response: URLResponse) -> Bool {
        guard response.url?.scheme?.lowercased() == "https",
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              response.mimeType?.lowercased().hasPrefix("image/") == true else { return false }
        return response.expectedContentLength <= Int64(byteLimit)
    }

    /// Remote images must be https without userinfo (which can disguise the host) and must not
    /// point at this device or a literal private address on the local network.
    nonisolated static func allowsRemoteURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host()?.lowercased(), !host.isEmpty else { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return false }
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let octets = bare.split(separator: ".").compactMap { UInt8($0) }
        if octets.count == 4, bare.split(separator: ".").count == 4 {
            switch (octets[0], octets[1]) {
            case (0, _), (10, _), (127, _), (169, 254), (192, 168): return false
            case (172, 16...31), (100, 64...127): return false
            default: return true
            }
        }
        if bare.contains(":") {
            return !(bare == "::1" || bare == "::" || bare.hasPrefix("fe80") || bare.hasPrefix("fc") || bare.hasPrefix("fd"))
        }
        return true
    }

    /// Redirects stay on allowed hosts and stop after 5 hops.
    nonisolated static func allowsRemoteRedirect(to url: URL?, count: Int) -> Bool {
        guard count <= 5, let url else { return false }
        return allowsRemoteURL(url)
    }

    /// Anonymous https fetch with a hard byte cap, off the main actor.
    private nonisolated static func fetchRemote(_ url: URL) async -> Data? {
        guard allowsRemoteURL(url) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        return await RemoteFetch().run(request)
    }

    /// Remote images only load after the user asks (they leak IP and read time to the host).
    static func remoteCacheKey(_ url: URL) -> String { "remote:" + url.absoluteString }

    /// Bytes for a Markdown image: workspace-relative paths go through the authenticated
    /// file-download API; https URLs load anonymously,
    /// streamed with a hard byte cap.
    /// The account's task scope is checked before caching so a closed account never stores late results.
    func load(_ source: MarkdownImageSource,
              workspace: WorkspaceContext?,
              scope: AccountTaskScope) async -> Data? {
        switch source {
        case .remote(let url):
            // Plain http is not fetched: no TLS for third-party content.
            // Keyed by URL alone: once the user has loaded a URL, other copies of it show without
            // asking again (nothing new is disclosed to that host by reusing the cached bytes).
            let key = Self.remoteCacheKey(url)
            if let hit = cachedData(forKey: key) { return hit }
            guard url.scheme?.lowercased() == "https",
                  let data = await Self.fetchRemote(url),
                  scope.isActive else { return nil }
            cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
            return data
        case .workspace(let path):
            guard let workspace else { return nil }
            let key = "workspace:" + workspace.workspaceJid + "#" + (workspace.sessionId ?? "") + ":" + path
            if let at = workspaceFetchedAt[key], Date().timeIntervalSince(at) < Self.workspaceTTL,
               let hit = cachedData(forKey: key) { return hit }
            // Bytes from the user's own authenticated workspace; the server bounds file size.
            guard let data = try? await workspace.client.downloadWorkspaceFile(
                    workspaceJid: workspace.workspaceJid, sessionId: workspace.sessionId, path: path),
                  data.count <= Self.byteLimit,
                  scope.isActive else { return nil }
            cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
            let now = Date()
            pruneWorkspaceStamps(now: now)
            workspaceFetchedAt[key] = now
            return data
        }
    }
}

extension MarkdownImageStore {
    /// Loads `source` for the message's own session (`sessionKey`, e.g. `<workspace>#agent:<id>`);
    /// without one (review pane, streaming turn) the active session is used — the streaming row
    /// always renders the active session's reducer, so the two cannot diverge.
    func load(_ source: MarkdownImageSource, sessionKey: String?, for store: AppStore) async -> Data? {
        await load(source, workspace: Self.workspaceContext(of: store, sessionKey: sessionKey), scope: store.taskScope)
    }

    static func workspaceContext(of store: AppStore, sessionKey: String?) -> WorkspaceContext? {
        guard let client = store.apiClient else { return nil }
        let split = (sessionKey.flatMap { $0.isEmpty ? nil : $0 } ?? store.activeSessionKey).map(SessionAddress.split)
        guard let workspaceJid = split?.workspaceJid ?? store.selectedWorkspaceJid else { return nil }
        let sessionId: String?
        if let split {
            sessionId = split.sessionId.flatMap { $0.isEmpty ? nil : $0 }
        } else {
            sessionId = store.selectedSessionId.flatMap { $0.isEmpty ? nil : $0 }
        }
        return WorkspaceContext(client: client, workspaceJid: workspaceJid, sessionId: sessionId)
    }
}
