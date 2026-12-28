import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawSession

/// Bridges `AppStore` to `HappyClawChatUI`'s narrow `ChatUIHostContext` protocol without adding
/// members to the frozen `AppStore` type.
@MainActor
final class ChatUIHostBridge: ChatUIHostContext {
    private static let cache = NSMapTable<AppStore, ChatUIHostBridge>.weakToWeakObjects()

    private let store: AppStore

    /// Returns a stable bridge per live `AppStore` so repeated `HappyClawRootView(store:)`
    /// initializations preserve SwiftUI diffing and `\.chatUIHost` environment identity without
    /// creating a retain cycle.
    static func bridge(for store: AppStore) -> ChatUIHostBridge {
        if let existing = cache.object(forKey: store) {
            return existing
        }
        let created = ChatUIHostBridge(store: store)
        cache.setObject(created, forKey: store)
        return created
    }

    init(store: AppStore) {
        self.store = store
    }

    var accountToken: String {
        store.accountSession.map { String(describing: $0.id) } ?? "none"
    }

    var loginGeneration: UUID {
        store.loginGeneration
    }

    var markdownImageStore: MarkdownImageStore? {
        store.accountSession?.markdownImageStore
    }

    var taskScope: AccountTaskScope {
        store.taskScope
    }

    func showToast(_ message: String) {
        store.showToast(message)
    }

    func loadMarkdownImage(_ source: MarkdownImageSource, sessionKey: String?) async -> Data? {
        guard let images = store.accountSession?.markdownImageStore else { return nil }
        return await images.load(source, sessionKey: sessionKey, for: store)
    }

    func loadMarkdownImageWithPolicy(_ source: MarkdownImageSource, sessionKey: String?) async -> MarkdownImageStore.CachedDownloadResult? {
        guard let images = store.accountSession?.markdownImageStore else { return nil }
        return await images.loadWithPolicy(source, sessionKey: sessionKey, for: store)
    }
}
