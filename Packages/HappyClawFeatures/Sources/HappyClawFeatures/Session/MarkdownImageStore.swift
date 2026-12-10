import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// Account-scoped loader and bounded byte cache for images referenced from Markdown
/// (owned by `AccountSession`, so cached bytes never outlive or cross accounts).
@MainActor
final class MarkdownImageStore {
    static let byteLimit = 25 * 1024 * 1024

    /// Where a workspace-relative image path is resolved: the session the message belongs to.
    struct WorkspaceContext {
        let client: HappyClawAPIClient
        let workspaceJid: String
        let sessionId: String?
    }

    private let http: any HTTPTransport

    init(http: any HTTPTransport) { self.http = http }

    private let cache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 60
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    func cachedData(forKey key: String) -> Data? { cache.object(forKey: key as NSString) as Data? }

    /// Bytes for a Markdown image: workspace-relative paths go through the authenticated
    /// file-download API; http(s) URLs go through the account's
    /// HTTP transport without credentials or cookies.
    /// The account's task scope is checked before caching so a closed account never stores late results.
    func load(_ source: MarkdownImageSource,
              workspace: WorkspaceContext?,
              scope: AccountTaskScope) async -> Data? {
        switch source {
        case .remote(let url):
            let key = "remote:" + url.absoluteString
            if let hit = cachedData(forKey: key) { return hit }
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.httpShouldHandleCookies = false
            guard let (data, response) = try? await http.send(request),
                  (200..<300).contains(response.statusCode),
                  data.count <= Self.byteLimit,
                  scope.isActive else { return nil }
            cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
            return data
        case .workspace(let path):
            guard let workspace else { return nil }
            let key = "workspace:" + workspace.workspaceJid + "#" + (workspace.sessionId ?? "") + ":" + path
            if let hit = cachedData(forKey: key) { return hit }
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
    /// Loads `source` for the store's active session: relative paths resolve against that
    /// session's workspace, and results are dropped once the account's task scope closes.
    func load(_ source: MarkdownImageSource, for store: AppStore) async -> Data? {
        await load(source, workspace: Self.workspaceContext(of: store), scope: store.taskScope)
    }

    static func workspaceContext(of store: AppStore) -> WorkspaceContext? {
        guard let client = store.apiClient else { return nil }
        let split = store.activeSessionKey.map(SessionAddress.split)
        guard let workspaceJid = split?.0 ?? store.selectedWorkspaceJid else { return nil }
        let sessionId = [split?.1, store.selectedSessionId].compactMap { $0 }.first { !$0.isEmpty }
        return WorkspaceContext(client: client, workspaceJid: workspaceJid, sessionId: sessionId)
    }
}
