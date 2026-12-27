import HappyClawCore
import HappyClawFeatureSupport
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Builds a native UIKit `UIMenu` for long-pressing non-link assistant prose without lifting
/// the entire multi-screen `MarkdownProseText` or morphing into a raw-Markdown preview card.
public struct ChatMessageContextMenuProvider {
    #if canImport(UIKit)
    public static let messageMenuIdentifier = "io.happyclaw.chat.messageMenu"

    public let makeMenu: @MainActor (
        _ requestShare: @escaping @MainActor (URL) -> Void
    ) -> UIMenu

    public init(
        makeMenu: @escaping @MainActor (_ requestShare: @escaping @MainActor (URL) -> Void) -> UIMenu
    ) {
        self.makeMenu = makeMenu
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

        let links = HCLinkPolicy.webLinks(in: content)
        if !links.isEmpty {
            let linkMenus: [UIMenuElement] = links.map { url in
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

        let fileRefs = Self.menuFileReferences(in: content)
        if !fileRefs.isEmpty {
            let fileActions: [UIMenuElement] = fileRefs.map { path in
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
            case let .table(_, headers, rows):
                for cell in headers + rows.flatMap({ $0 }) where cell.contains("![") {
                    for ref in MarkdownImageExtractor.extract(from: cell).images {
                        if case let .workspace(path) = ref.source, MarkdownImageStore.isImagePath(path) {
                            out.insert(path)
                        }
                    }
                }
            case let .blockquote(_, text):
                if text.contains("![") {
                    collectInlineImagePaths(in: MarkdownReader.parse(text, cacheResult: false), depth: depth + 1, into: &out)
                }
            default:
                break
            }
        }
    }
}

/// Attaches the message menu to compact SwiftUI-drawn fallback blocks inside `nativeBody`
/// (task rows, math blocks, inline-math paragraphs, mermaid cards) so messages composed solely
/// of those blocks remain long-pressable without lifting the whole multi-screen message.
public struct HCCompactBlockContextMenuModifier: ViewModifier {
    @Environment(\.chatMessageCompactBlockMenu) private var buildMenu
    public let enabled: Bool

    @ViewBuilder
    public func body(content: Content) -> some View {
        if enabled, let buildMenu {
            content.contextMenu { buildMenu() }
        } else {
            content
        }
    }
}

extension EnvironmentValues {
    @Entry public var chatMessageContextMenuProvider: ChatMessageContextMenuProvider? = nil
    @Entry public var chatMessageCompactBlockMenu: (() -> AnyView)? = nil
}
