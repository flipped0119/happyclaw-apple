import Foundation
import SwiftUI
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawSession

/// Narrow host bridge injected by the app shell so pure ChatUI components (Markdown image loader,
/// Mermaid sheet dismissal on account switch, Markdown export task scoping) never depend on
/// `AppStore` or `SceneSession`.
@MainActor
public protocol ChatUIHostContext: AnyObject {
    var accountToken: String { get }
    var loginGeneration: UUID { get }
    var markdownImageStore: MarkdownImageStore? { get }
    var taskScope: AccountTaskScope { get }
    func showToast(_ message: String)
    func loadMarkdownImage(_ source: MarkdownImageSource, sessionKey: String?) async -> Data?
    func loadMarkdownImageWithPolicy(_ source: MarkdownImageSource, sessionKey: String?) async -> MarkdownImageStore.CachedDownloadResult?
}

public extension ChatUIHostContext {
    func loadMarkdownImageWithPolicy(_ source: MarkdownImageSource, sessionKey: String?) async -> MarkdownImageStore.CachedDownloadResult? {
        guard let data = await loadMarkdownImage(source, sessionKey: sessionKey) else { return nil }
        return MarkdownImageStore.CachedDownloadResult(data: data, cacheable: true)
    }
}

extension EnvironmentValues {
    @Entry public var chatUIHost: (any ChatUIHostContext)? = nil
}
