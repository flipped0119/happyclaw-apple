import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport

extension HCShareCardImageLoader {
    /// Every image block of `blocks`, loaded or with the reason it is not.
    static func load(blocks: [MarkdownBlock], sessionKey: String?, store: AppStore) async -> [Int: HCShareCardImage] {
        await loadWithPolicy(
            blocks: blocks,
            sessionKey: sessionKey,
            images: store.accountSession?.markdownImageStore
        ) { source, key in
            guard let images = store.accountSession?.markdownImageStore else { return nil }
            return await images.loadWithPolicy(source, sessionKey: key, for: store)
        }
    }

    static func load(
        _ source: MarkdownImageSource,
        sessionKey: String?,
        images: MarkdownImageStore,
        store: AppStore
    ) async -> HCShareCardImage {
        await loadWithPolicy(source, sessionKey: sessionKey, images: images) { src, key in
            await images.loadWithPolicy(src, sessionKey: key, for: store)
        }
    }
}
