import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Action kinds dispatched from a chat message's context menu (both native UIKit menus on prose/tables
/// and SwiftUI compact-block menus on task/math/mermaid blocks).
public enum ChatMessageContextMenuAction: Equatable, Sendable {
    case shareCard
    case copyAll
    case selectText
    case quote
    case openLinkInApp(URL)
    case openLinkOutside(URL)
    case copyLink(URL)
    case shareLink(URL)
    case previewFile(String)
    case delete
}

/// Pure value payload describing one message row's context menu state so `ChatMessageContextMenuProvider`
/// compares by value + dispatcher identity without capturing closures in `EnvironmentValues`.
public struct ChatMessageContextMenuDescriptor: Equatable, Sendable {
    public let messageId: String
    public let chatJid: String
    public let content: String
    public let hasVisibleText: Bool
    public let canDelete: Bool
    public let deleteBusy: Bool

    public init(
        messageId: String,
        chatJid: String,
        content: String,
        hasVisibleText: Bool = true,
        canDelete: Bool,
        deleteBusy: Bool
    ) {
        self.messageId = messageId
        self.chatJid = chatJid
        self.content = content
        self.hasVisibleText = hasVisibleText
        self.canDelete = canDelete
        self.deleteBusy = deleteBusy
    }
}

/// Stable reference-identity dispatcher owned at list scope (`ChatRowActionPresenter`) so rows never
/// allocate or inject closures into `EnvironmentValues`.
@MainActor
public protocol ChatMessageContextMenuDispatcher: AnyObject {
    func perform(
        _ action: ChatMessageContextMenuAction,
        for descriptor: ChatMessageContextMenuDescriptor
    )
}

/// Builds a native UIKit `UIMenu` (and SwiftUI compact-block menu) for long-pressing non-link
/// assistant prose without lifting the entire multi-screen `MarkdownProseText` or morphing into a
/// raw-Markdown preview card.
///
/// Compares by pure descriptor equality plus dispatcher reference identity (`===`) so SwiftUI skips
/// subtree invalidation when an unchanged row re-evaluates.
public struct ChatMessageContextMenuProvider: Equatable {
    #if canImport(UIKit)
    public static let messageMenuIdentifier = "io.happyclaw.chat.messageMenu"

    /// Reference box for custom UIKit menu builders (used by tests) so the struct holds no closure.
    private final class CustomMenuBox {
        let build: @MainActor (_ requestShare: @escaping @MainActor (URL) -> Void) -> UIMenu

        init(build: @escaping @MainActor (_ requestShare: @escaping @MainActor (URL) -> Void) -> UIMenu) {
            self.build = build
        }
    }
    #endif

    private enum Backing {
        case structured(ChatMessageContextMenuDescriptor, any ChatMessageContextMenuDispatcher)
        #if canImport(UIKit)
        case custom(CustomMenuBox)
        #endif
    }

    private let backing: Backing

    public init(
        descriptor: ChatMessageContextMenuDescriptor,
        dispatcher: any ChatMessageContextMenuDispatcher
    ) {
        self.backing = .structured(descriptor, dispatcher)
    }

    #if canImport(UIKit)
    public init(
        makeMenu: @escaping @MainActor (_ requestShare: @escaping @MainActor (URL) -> Void) -> UIMenu
    ) {
        self.backing = .custom(CustomMenuBox(build: makeMenu))
    }
    #endif

    public var descriptor: ChatMessageContextMenuDescriptor? {
        if case let .structured(descriptor, _) = backing { return descriptor }
        return nil
    }

    public var dispatcher: (any ChatMessageContextMenuDispatcher)? {
        if case let .structured(_, dispatcher) = backing { return dispatcher }
        return nil
    }

    public nonisolated static func == (lhs: ChatMessageContextMenuProvider, rhs: ChatMessageContextMenuProvider) -> Bool {
        #if canImport(UIKit)
        switch (lhs.backing, rhs.backing) {
        case let (.structured(lDesc, lDisp), .structured(rDesc, rDisp)):
            return lDesc == rDesc && lDisp === rDisp
        case let (.custom(lBox), .custom(rBox)):
            return lBox === rBox
        default:
            return false
        }
        #else
        switch (lhs.backing, rhs.backing) {
        case let (.structured(lDesc, lDisp), .structured(rDesc, rDisp)):
            return lDesc == rDesc && lDisp === rDisp
        }
        #endif
    }

    #if canImport(UIKit)
    @MainActor
    public func makeMenu(
        _ requestShare: @escaping @MainActor (URL) -> Void
    ) -> UIMenu {
        switch backing {
        case let .custom(box):
            return box.build(requestShare)
        case let .structured(descriptor, dispatcher):
            return Self.buildMessageMenu(
                content: descriptor.content,
                canDelete: descriptor.canDelete,
                deleteBusy: descriptor.deleteBusy,
                onShareCard: { dispatcher.perform(.shareCard, for: descriptor) },
                onCopyAll: { dispatcher.perform(.copyAll, for: descriptor) },
                onSelectText: { dispatcher.perform(.selectText, for: descriptor) },
                onQuote: { dispatcher.perform(.quote, for: descriptor) },
                onOpenLinkInApp: { url in dispatcher.perform(.openLinkInApp(url), for: descriptor) },
                onOpenLinkOutside: { url in dispatcher.perform(.openLinkOutside(url), for: descriptor) },
                onCopyLink: { url in dispatcher.perform(.copyLink(url), for: descriptor) },
                onShareLink: { url in requestShare(url) },
                onPreviewFile: { path in dispatcher.perform(.previewFile(path), for: descriptor) },
                onDelete: { dispatcher.perform(.delete, for: descriptor) }
            )
        }
    }

    /// Anchors the UIKit context menu to a 1×1 transparent subview at the user's touch point
    /// so UIKit presents the native menu cleanly beside the finger with zero full-message lift
    /// or crossfade ghosting.
    @MainActor
    public static func targetedTouchAnchorPreview(
        in container: UIView,
        anchorView: UIView,
        at location: CGPoint
    ) -> UITargetedPreview? {
        guard container.window != nil else { return nil }
        if anchorView.superview !== container {
            anchorView.isUserInteractionEnabled = false
            anchorView.isOpaque = false
            anchorView.backgroundColor = .clear
            anchorView.isAccessibilityElement = false
            container.addSubview(anchorView)
        }
        let maxX = max(0, container.bounds.width - 1)
        let maxY = max(0, container.bounds.height - 1)
        let clampedX = min(max(0, location.x), maxX)
        let clampedY = min(max(0, location.y), maxY)
        anchorView.frame = CGRect(x: clampedX, y: clampedY, width: 1, height: 1)

        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.shadowPath = UIBezierPath()
        return UITargetedPreview(view: anchorView, parameters: parameters)
    }

    @MainActor
    public static func buildMessageMenu(
        content: String,
        canDelete: Bool,
        deleteBusy: Bool,
        onShareCard: @escaping @MainActor () -> Void,
        onCopyAll: @escaping @MainActor () -> Void,
        onSelectText: @escaping @MainActor () -> Void,
        onQuote: @escaping @MainActor () -> Void,
        onOpenLinkInApp: @escaping @MainActor (URL) -> Void,
        onOpenLinkOutside: @escaping @MainActor (URL) -> Void,
        onCopyLink: @escaping @MainActor (URL) -> Void,
        onShareLink: @escaping @MainActor (URL) -> Void,
        onPreviewFile: @escaping @MainActor (String) -> Void,
        onDelete: @escaping @MainActor () -> Void
    ) -> UIMenu {
        var elements: [UIMenuElement] = [
            UIAction(title: "分享回复", image: UIImage(systemName: "square.and.arrow.up")) { _ in onShareCard() },
            UIAction(title: "复制全文", image: UIImage(systemName: "doc.on.doc")) { _ in onCopyAll() },
            UIAction(title: "自由选择文本", image: UIImage(systemName: "selection.pin.in.out")) { _ in onSelectText() },
            UIAction(title: "引用并追问", image: UIImage(systemName: "quote.bubble")) { _ in onQuote() },
        ]

        let menuMeta = ChatMessageMenuMetadataCache.shared.metadata(for: content) {
            Self.menuFileReferences(in: $0)
        }
        if !menuMeta.webLinks.isEmpty {
            let linkMenus: [UIMenuElement] = menuMeta.webLinks.map { url in
                UIMenu(
                    title: HCLinkPolicy.shortTitle(url),
                    image: UIImage(systemName: "link"),
                    children: [
                        UIAction(title: "打开", image: UIImage(systemName: "safari")) { _ in onOpenLinkInApp(url) },
                        UIAction(title: "在浏览器中打开", image: UIImage(systemName: "arrow.up.forward.app")) { _ in onOpenLinkOutside(url) },
                        UIAction(title: "复制链接", image: UIImage(systemName: "link")) { _ in onCopyLink(url) },
                        UIAction(title: "分享链接", image: UIImage(systemName: "square.and.arrow.up")) { _ in onShareLink(url) },
                    ]
                )
            }
            elements.append(UIMenu(title: "链接", options: .displayInline, children: linkMenus))
        }

        if !menuMeta.fileRefs.isEmpty {
            let fileActions: [UIMenuElement] = menuMeta.fileRefs.map { path in
                UIAction(title: path, image: UIImage(systemName: "doc.text.magnifyingglass")) { _ in onPreviewFile(path) }
            }
            elements.append(UIMenu(title: "文件", options: .displayInline, children: fileActions))
        }

        if canDelete {
            let deleteAction = UIAction(
                title: "删除消息",
                image: UIImage(systemName: "trash"),
                attributes: deleteBusy ? [.destructive, .disabled] : [.destructive]
            ) { _ in onDelete() }
            elements.append(UIMenu(title: "", options: .displayInline, children: [deleteAction]))
        }

        return UIMenu(title: "", children: elements)
    }
    #endif

    /// Workspace file references shown in the message's "文件" menu section: excludes paths
    /// already rendered inline as Markdown images so image galleries never crowd out code/doc links.
    public nonisolated static func menuFileReferences(in content: String) -> [String] {
        let refs = WorkspacePath.references(in: content)
        guard !refs.isEmpty else { return [] }
        var inlineImages = Set<String>()
        if content.contains("![") {
            collectInlineImagePaths(in: MarkdownReader.parse(content, cacheResult: true), depth: 0, into: &inlineImages)
        }
        return Array(refs.filter { !inlineImages.contains($0) }.prefix(6))
    }

    private nonisolated static func collectInlineImagePaths(
        in blocks: [MarkdownBlock],
        depth: Int,
        into out: inout Set<String>
    ) {
        guard depth <= 3 else { return }
        for block in blocks {
            switch block {
            case let .image(_, _, .workspace(path)):
                if MarkdownImageStore.isImagePath(path) { out.insert(path) }
            case let .table(_, headers, rows, _):
                for cell in headers + rows.flatMap({ $0 }) where cell.contains("![") {
                    for ref in MarkdownImageExtractor.extract(from: cell).images {
                        if case let .workspace(path) = ref.source, MarkdownImageStore.isImagePath(path) {
                            out.insert(path)
                        }
                    }
                }
            case let .blockquote(_, text), let .alert(_, _, text):
                if text.contains("![") {
                    collectInlineImagePaths(in: MarkdownReader.parse(text, cacheResult: false), depth: depth + 1, into: &out)
                }
            case let .details(_, _, body):
                if body.contains("![") {
                    collectInlineImagePaths(in: MarkdownReader.parse(body, cacheResult: false), depth: depth + 1, into: &out)
                }
            default:
                break
            }
        }
    }
}

/// SwiftUI menu items constructed directly from pure descriptor data and a stable reference
/// dispatcher, replacing the closure-typed `chatMessageCompactBlockMenu` environment key.
public struct HCMessageContextMenuItems: View {
    public let descriptor: ChatMessageContextMenuDescriptor
    public let dispatcher: any ChatMessageContextMenuDispatcher

    public init(
        descriptor: ChatMessageContextMenuDescriptor,
        dispatcher: any ChatMessageContextMenuDispatcher
    ) {
        self.descriptor = descriptor
        self.dispatcher = dispatcher
    }

    public var body: some View {
        if descriptor.hasVisibleText {
            Button("分享回复", systemImage: "square.and.arrow.up") {
                dispatcher.perform(.shareCard, for: descriptor)
            }
            Button("复制全文", systemImage: "doc.on.doc") {
                dispatcher.perform(.copyAll, for: descriptor)
            }
            Button("自由选择文本", systemImage: "selection.pin.in.out") {
                dispatcher.perform(.selectText, for: descriptor)
            }
            Button("引用并追问", systemImage: "quote.bubble") {
                dispatcher.perform(.quote, for: descriptor)
            }
            let menuMeta = ChatMessageMenuMetadataCache.shared.metadata(for: descriptor.content) {
                ChatMessageContextMenuProvider.menuFileReferences(in: $0)
            }
            if !menuMeta.webLinks.isEmpty {
                Section("链接") {
                    ForEach(menuMeta.webLinks, id: \.absoluteString) { url in
                        Menu(HCLinkPolicy.shortTitle(url)) {
                            Button("打开", systemImage: "safari") {
                                dispatcher.perform(.openLinkInApp(url), for: descriptor)
                            }
                            Button("在浏览器中打开", systemImage: "arrow.up.forward.app") {
                                dispatcher.perform(.openLinkOutside(url), for: descriptor)
                            }
                            Button("复制链接", systemImage: "link") {
                                dispatcher.perform(.copyLink(url), for: descriptor)
                            }
                            ShareLink(item: url) {
                                Label("分享链接", systemImage: "square.and.arrow.up")
                            }
                        }
                    }
                }
            }
            if !menuMeta.fileRefs.isEmpty {
                Section("文件") {
                    ForEach(menuMeta.fileRefs, id: \.self) { path in
                        Button {
                            dispatcher.perform(.previewFile(path), for: descriptor)
                        } label: {
                            Label(path, systemImage: "doc.text.magnifyingglass")
                        }
                    }
                }
            }
        }
        if descriptor.canDelete {
            Button("删除消息", systemImage: "trash", role: .destructive) {
                dispatcher.perform(.delete, for: descriptor)
            }
            .disabled(descriptor.deleteBusy)
        }
    }
}

/// Attaches the message menu to compact SwiftUI-drawn fallback blocks inside `nativeBody`
/// (task rows, math blocks, inline-math paragraphs, mermaid cards) so messages composed solely
/// of those blocks remain long-pressable without lifting the whole multi-screen message or
/// wrapping `content` in a structural `if/else` branch.
public struct HCCompactBlockContextMenuModifier: ViewModifier {
    @Environment(\.chatMessageContextMenuProvider) private var provider
    public let enabled: Bool

    public init(enabled: Bool) {
        self.enabled = enabled
    }

    public func body(content: Content) -> some View {
        content.contextMenu {
            if enabled,
               let descriptor = provider?.descriptor,
               let dispatcher = provider?.dispatcher {
                HCMessageContextMenuItems(descriptor: descriptor, dispatcher: dispatcher)
            }
        }
    }
}

extension EnvironmentValues {
    @Entry public var chatMessageContextMenuProvider: ChatMessageContextMenuProvider? = nil
}
