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

    func cachedData(forKey key: String) -> Data? { cache.object(forKey: key as NSString) as Data? }

    /// Remote images never share the account transport: an ephemeral, cookie-less session with no
    /// auth middleware, so an attacker-chosen host in Markdown cannot receive account credentials.
    private nonisolated static let remoteSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    /// Refuses any redirect that leaves https, so an https link cannot be bounced to cleartext.
    private final class HTTPSOnlyRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            request.url?.scheme?.lowercased() == "https" ? request : nil
        }
    }

    /// Streams an anonymous https response off the main actor, giving up as soon as the declared
    /// or received size passes `byteLimit` so an oversized image is never fully buffered.
    private nonisolated static func fetchRemote(_ url: URL) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        guard let (bytes, response) = try? await remoteSession.bytes(for: request, delegate: HTTPSOnlyRedirects()),
              response.url?.scheme?.lowercased() == "https",
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              response.expectedContentLength <= Int64(byteLimit) else { return nil }
        var data = Data()
        if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
        var chunk = [UInt8]()
        chunk.reserveCapacity(64 * 1024)
        do {
            for try await byte in bytes {
                chunk.append(byte)
                if chunk.count == 64 * 1024 {
                    data.append(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                    if data.count > byteLimit { return nil }
                }
            }
        } catch { return nil }
        data.append(contentsOf: chunk)
        return data.count > byteLimit ? nil : data
    }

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
            let key = "remote:" + url.absoluteString
            if let hit = cachedData(forKey: key) { return hit }
            guard url.scheme?.lowercased() == "https",
                  let data = await Self.fetchRemote(url),
                  scope.isActive else { return nil }
            cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
            return data
        case .workspace(let path):
            guard let workspace else { return nil }
            let key = "workspace:" + workspace.workspaceJid + "#" + (workspace.sessionId ?? "") + ":" + path
            if let hit = cachedData(forKey: key) { return hit }
            // Bytes from the user's own authenticated workspace; the server bounds file size.
            guard let data = try? await workspace.client.downloadWorkspaceFile(
                    workspaceJid: workspace.workspaceJid, sessionId: workspace.sessionId, path: path),
                  data.count <= Self.byteLimit,
                  scope.isActive else { return nil }
            cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
            return data
        }
    }
}

extension MarkdownImageStore {
    /// Loads `source` for the message's own session (`sessionKey`, e.g. `<workspace>#agent:<id>`);
    /// without one (review pane, streaming turn) the active session is used.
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
