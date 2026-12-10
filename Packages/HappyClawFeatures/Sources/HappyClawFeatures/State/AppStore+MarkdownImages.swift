import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// Bounded byte cache for images referenced from Markdown, so scrolling never refetches them.
final class MarkdownImageDataCache: @unchecked Sendable {
    static let shared = MarkdownImageDataCache()
    private let cache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 60; cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    func data(forKey key: String) -> Data? { cache.object(forKey: key as NSString) as Data? }
    func store(_ data: Data, forKey key: String) { cache.setObject(data as NSData, forKey: key as NSString, cost: data.count) }
}

extension AppStore {
    static let markdownImageByteLimit = 25 * 1024 * 1024

    /// Bytes for a Markdown image: workspace-relative paths go through the authenticated
    /// file-download API of the active session's workspace; http(s) URLs load without credentials.
    public func loadMarkdownImage(_ source: MarkdownImageSource) async -> Data? {
        let scope = taskScope
        switch source {
        case .remote(let url):
            let key = "remote:" + url.absoluteString
            if let hit = MarkdownImageDataCache.shared.data(forKey: key) { return hit }
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.httpShouldHandleCookies = false
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                  data.count <= Self.markdownImageByteLimit,
                  scope.isActive else { return nil }
            MarkdownImageDataCache.shared.store(data, forKey: key)
            return data
        case .workspace(let path):
            guard let client = apiClient else { return nil }
            let split = activeSessionKey.map(SessionAddress.split)
            guard let workspaceJid = split?.0 ?? selectedWorkspaceJid else { return nil }
            let sessionId: String? = {
                if let sid = split?.1, !sid.isEmpty { return sid }
                if let sid = selectedSessionId, !sid.isEmpty { return sid }
                return nil
            }()
            let key = "workspace:" + identityNamespace + ":" + workspaceJid + "#" + (sessionId ?? "") + ":" + path
            if let hit = MarkdownImageDataCache.shared.data(forKey: key) { return hit }
            guard let data = try? await client.downloadWorkspaceFile(workspaceJid: workspaceJid, sessionId: sessionId, path: path),
                  data.count <= Self.markdownImageByteLimit,
                  scope.isActive else { return nil }
            MarkdownImageDataCache.shared.store(data, forKey: key)
            return data
        }
    }
}
