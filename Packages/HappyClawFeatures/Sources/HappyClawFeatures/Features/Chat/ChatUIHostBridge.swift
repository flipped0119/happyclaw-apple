import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawSession

/// Bridges `AppStore` to `HappyClawChatUI`'s narrow `ChatUIHostContext` protocol without adding
/// members to the frozen `AppStore` type.
@MainActor
final class ChatUIHostBridge: ChatUIHostContext {
    private let store: AppStore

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
}
