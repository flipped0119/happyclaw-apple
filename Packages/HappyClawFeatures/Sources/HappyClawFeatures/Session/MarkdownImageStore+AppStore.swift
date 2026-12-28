import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit

extension MarkdownImageStore {
    /// Loads `source` for the message's own session (`sessionKey`, e.g. `<workspace>#agent:<id>`);
    /// without one (review pane, streaming turn) the active session is used — the streaming row
    /// always renders the active session's reducer, so the two cannot diverge.
    func load(_ source: MarkdownImageSource, sessionKey: String?, for store: AppStore) async -> Data? {
        await loadWithPolicy(source, sessionKey: sessionKey, for: store)?.data
    }

    func loadWithPolicy(_ source: MarkdownImageSource, sessionKey: String?, for store: AppStore) async -> CachedDownloadResult? {
        let context = Self.workspaceContext(of: store, sessionKey: sessionKey)
        let effective = Self.strippingCustomCwdPrefix(source, workspaceJid: context?.workspaceJid, in: store)
        return await loadWithPolicy(effective, workspace: context, scope: store.taskScope)
    }

    /// Maps host-mode absolute paths under the workspace's `customCwd` (whose leading `/` was
    /// normalized away by `MarkdownImageSource.resolve`) back to workspace-relative paths.
    static func strippingCustomCwdPrefix(
        _ source: MarkdownImageSource,
        workspaceJid: String?,
        in store: AppStore
    ) -> MarkdownImageSource {
        guard let wsJid = workspaceJid else { return source }
        let rawCwd = store.workspaces.first(where: { $0.jid == wsJid })?.customCwd
        return strippingCustomCwdPrefix(source, customCwd: rawCwd)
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
        let cachedDownload: WorkspaceContext.CachedDownload?
        if let session = store.accountSession {
            let expectedEpoch = store.sharedData.messageCacheUserEpoch
            cachedDownload = { @Sendable [weak session] workspaceJid, sessionId, path in
                guard let session else { throw CancellationError() }
                let valid = await MainActor.run {
                    !session.isClosed && session.store.sharedData.messageCacheUserEpoch == expectedEpoch
                }
                guard valid else { throw CancellationError() }
                let result = try await session.downloadWorkspaceFileCachedWithPolicy(
                    workspaceJid: workspaceJid, sessionId: sessionId, path: path)
                return CachedDownloadResult(data: result.data, cacheable: result.cacheable)
            }
        } else {
            cachedDownload = nil
        }
        return WorkspaceContext(
            client: client,
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            cachedDownload: cachedDownload
        )
    }
}
