import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit

/// One previewable image inside the full-screen lightbox gallery.
public enum HCImageGalleryItem: Identifiable, Sendable, Equatable {
    case attachment(
        chatJid: String,
        messageId: String,
        attachmentIndex: Int,
        attachment: MessageAttachment
    )
    case markdown(
        source: MarkdownImageSource,
        alt: String,
        sessionKey: String?,
        baseDirectory: String?,
        preloadedData: Data?,
        preloadedBitmap: ChatBitmap?,
        identity: String,
        saveKey: String
    )

    public var id: String {
        switch self {
        case let .attachment(chatJid, messageId, index, attachment):
            "att|\(chatJid)|\(messageId)|\(index)|\(attachment.id)"
        case let .markdown(_, _, _, _, _, _, identity, saveKey):
            "md|\(saveKey)|\(identity)"
        }
    }

    public static func == (lhs: HCImageGalleryItem, rhs: HCImageGalleryItem) -> Bool {
        switch (lhs, rhs) {
        case let (
            .attachment(lChat, lMsg, lIdx, lAtt),
            .attachment(rChat, rMsg, rIdx, rAtt)
        ):
            return lChat == rChat && lMsg == rMsg && lIdx == rIdx && lAtt == rAtt
        case let (
            .markdown(lSource, lAlt, lSession, lBase, lData, lBitmap, lId, lSave),
            .markdown(rSource, rAlt, rSession, rBase, rData, rBitmap, rId, rSave)
        ):
            return lSource == rSource
                && lAlt == rAlt
                && lSession == rSession
                && lBase == rBase
                && lData == rData
                && lBitmap?.cgImage === rBitmap?.cgImage
                && lId == rId
                && lSave == rSave
        default:
            return false
        }
    }

    func withPreloaded(data: Data?, bitmap: ChatBitmap?) -> HCImageGalleryItem {
        switch self {
        case .attachment:
            return self
        case let .markdown(source, alt, sessionKey, baseDirectory, existingData, existingBitmap, identity, saveKey):
            return .markdown(
                source: source,
                alt: alt,
                sessionKey: sessionKey,
                baseDirectory: baseDirectory,
                preloadedData: data ?? existingData,
                preloadedBitmap: bitmap ?? existingBitmap,
                identity: identity,
                saveKey: saveKey
            )
        }
    }
}

/// Ordered collection of images opened in the full-screen lightbox, together with the starting page.
public struct HCImageGalleryCollection: Sendable, Equatable {
    public let items: [HCImageGalleryItem]
    public let initialIndex: Int

    public init(items: [HCImageGalleryItem], initialIndex: Int = 0) {
        self.items = items
        self.initialIndex = HCImageGalleryPolicy.clampedIndex(initialIndex, count: items.count)
    }

    public var isEmpty: Bool { items.isEmpty }
    public var count: Int { items.count }
    public var isMultiImage: Bool { items.count > 1 }

    public func item(at index: Int) -> HCImageGalleryItem? {
        guard items.indices.contains(index) else { return nil }
        return items[index]
    }

    public func canGoPrevious(from index: Int) -> Bool {
        HCImageGalleryPolicy.canGoPrevious(currentIndex: index, count: items.count)
    }

    public func canGoNext(from index: Int) -> Bool {
        HCImageGalleryPolicy.canGoNext(currentIndex: index, count: items.count)
    }

    public func pageIndicatorText(at index: Int) -> String? {
        HCImageGalleryPolicy.pageIndicatorText(currentIndex: index, count: items.count)
    }
}

/// Pure, privacy-preserving collection and navigation policy for the image lightbox gallery.
public enum HCImageGalleryPolicy {
    private static let maxBlockquoteDepth = 8

    public static func markdownIdentity(for source: MarkdownImageSource) -> String {
        switch source {
        case .remote(let url):
            url.absoluteString
        case .workspace(let path):
            "workspace:" + path
        }
    }

    public static func markdownSlot(sessionKey: String?, identity: String) -> String {
        "\(sessionKey ?? "")|\(identity)"
    }

    public static func markdownSaveKey(sessionKey: String?, identity: String) -> String {
        "md:" + markdownSlot(sessionKey: sessionKey, identity: identity)
    }

    public static func markdownSource(fromIdentity identity: String) -> MarkdownImageSource {
        if identity.hasPrefix("workspace:") {
            return .workspace(String(identity.dropFirst("workspace:".count)))
        }
        if let url = URL(string: identity),
           let scheme = url.scheme?.lowercased(),
           scheme == "https" || scheme == "http" {
            return .remote(url)
        }
        return .workspace(identity)
    }

    public static func markdownSessionKey(fromSaveKey saveKey: String, identity: String) -> String? {
        guard saveKey.hasPrefix("md:") else { return nil }
        let slot = String(saveKey.dropFirst(3))
        let suffix = "|" + identity
        guard slot.hasSuffix(suffix) else { return nil }
        let prefix = String(slot.dropLast(suffix.count))
        return prefix.isEmpty ? nil : prefix
    }

    public static func galleryItem(
        from request: ChatImagePreviewRequest,
        fallbackSessionKey: String? = nil
    ) -> HCImageGalleryItem {
        switch request {
        case let .attachment(chatJid, messageId, attachmentIndex, attachment):
            return .attachment(
                chatJid: chatJid,
                messageId: messageId,
                attachmentIndex: attachmentIndex,
                attachment: attachment
            )
        case let .markdown(data, bitmap, identity, saveKey, alt):
            let resolvedSessionKey = markdownSessionKey(fromSaveKey: saveKey, identity: identity) ?? fallbackSessionKey
            return .markdown(
                source: markdownSource(fromIdentity: identity),
                alt: alt,
                sessionKey: resolvedSessionKey,
                baseDirectory: nil,
                preloadedData: data,
                preloadedBitmap: bitmap,
                identity: identity,
                saveKey: saveKey
            )
        }
    }

    public static func singleItemCollection(
        for request: ChatImagePreviewRequest,
        fallbackSessionKey: String? = nil
    ) -> HCImageGalleryCollection {
        HCImageGalleryCollection(
            items: [galleryItem(from: request, fallbackSessionKey: fallbackSessionKey)],
            initialIndex: 0
        )
    }

    /// Collects all previewable image attachments from a single message while preserving server indices.
    public static func collect(
        chatJid: String,
        messageId: String,
        attachments: [MessageAttachment]
    ) -> [HCImageGalleryItem] {
        attachments.enumerated().compactMap { index, attachment in
            guard attachment.isImage else { return nil }
            return .attachment(
                chatJid: chatJid,
                messageId: messageId,
                attachmentIndex: index,
                attachment: attachment
            )
        }
    }

    /// Builds a single-message attachment gallery anchored at `attachmentIndex`.
    public static func collection(
        forAttachmentIndex attachmentIndex: Int,
        chatJid: String,
        messageId: String,
        attachments: [MessageAttachment]
    ) -> HCImageGalleryCollection {
        let items = collect(chatJid: chatJid, messageId: messageId, attachments: attachments)
        let targetIndex = items.firstIndex { item in
            if case let .attachment(_, _, index, _) = item {
                return index == attachmentIndex
            }
            return false
        } ?? 0
        return HCImageGalleryCollection(items: items, initialIndex: targetIndex)
    }

    /// Extracts rendered Markdown image references in document order, including nested blockquotes
    /// and table cells while skipping fenced code blocks and inline code spans.
    public static func extractMarkdownImages(from content: String) -> [MarkdownImageExtractor.Extracted] {
        guard content.contains("![") else { return [] }
        var collected: [MarkdownImageExtractor.Extracted] = []
        appendMarkdownImages(from: content, depth: 0, into: &collected)
        return collected
    }

    private static func appendMarkdownImages(
        from content: String,
        depth: Int,
        into collected: inout [MarkdownImageExtractor.Extracted]
    ) {
        guard depth <= maxBlockquoteDepth, content.contains("![") else { return }
        for block in MarkdownReader.parse(content) {
            switch block {
            case let .image(_, alt, source):
                collected.append(MarkdownImageExtractor.Extracted(alt: alt, source: source))
            case let .blockquote(_, text), let .alert(_, _, text):
                appendMarkdownImages(from: text, depth: depth + 1, into: &collected)
            case let .details(_, _, body):
                appendMarkdownImages(from: body, depth: depth + 1, into: &collected)
            case let .table(_, headers, rows, _):
                for header in headers where header.contains("![") {
                    collected.append(contentsOf: MarkdownImageExtractor.extract(from: header).images)
                }
                for row in rows {
                    for cell in row where cell.contains("![") {
                        collected.append(contentsOf: MarkdownImageExtractor.extract(from: cell).images)
                    }
                }
            default:
                break
            }
        }
    }

    /// Collects all previewable images across a conversation in message order.
    ///
    /// Security boundary: unapproved third-party remote URLs are skipped unless `isApprovedRemote`
    /// returns true or the image matches the already-loaded `clickedRequest`, so swiping the
    /// gallery never auto-fetches unconsented external URLs.
    public static func collect(
        from messages: [ChatMessage],
        fallbackSessionKey: String? = nil,
        clickedRequest: ChatImagePreviewRequest? = nil,
        isApprovedRemote: (URL, String) -> Bool = { _, _ in false }
    ) -> [HCImageGalleryItem] {
        var items: [HCImageGalleryItem] = []
        var seenIDs = Set<String>()

        for message in messages {
            guard !message.isSystemMessage, !message.isHiddenFollowUpInTimeline else { continue }
            let sessionKey = message.chatJid.isEmpty ? fallbackSessionKey : message.chatJid

            if message.content.contains("![") {
                for extracted in extractMarkdownImages(from: message.content) {
                    let identity = markdownIdentity(for: extracted.source)
                    let slot = markdownSlot(sessionKey: sessionKey, identity: identity)
                    let saveKey = "md:" + slot
                    let candidateID = "md|\(saveKey)|\(identity)"
                    let isClickedItem = clickedRequest?.id == candidateID

                    switch extracted.source {
                    case .workspace(let path):
                        guard MarkdownImageStore.isImagePath(path) else { continue }
                    case .remote(let url):
                        let approved = MarkdownImageStore.allowsRemoteURL(url) && isApprovedRemote(url, slot)
                        guard approved || isClickedItem else { continue }
                    }

                    guard seenIDs.insert(candidateID).inserted else { continue }
                    var preloadedData: Data?
                    var preloadedBitmap: ChatBitmap?
                    if isClickedItem, case let .markdown(data, bitmap, _, _, _) = clickedRequest {
                        preloadedData = data
                        preloadedBitmap = bitmap
                    }
                    items.append(
                        .markdown(
                            source: extracted.source,
                            alt: extracted.alt,
                            sessionKey: sessionKey,
                            baseDirectory: nil,
                            preloadedData: preloadedData,
                            preloadedBitmap: preloadedBitmap,
                            identity: identity,
                            saveKey: saveKey
                        )
                    )
                }
            }

            if let attachments = message.attachments {
                for (index, attachment) in attachments.enumerated() where attachment.isImage {
                    let item = HCImageGalleryItem.attachment(
                        chatJid: message.chatJid,
                        messageId: message.id,
                        attachmentIndex: index,
                        attachment: attachment
                    )
                    guard seenIDs.insert(item.id).inserted else { continue }
                    items.append(item)
                }
            }
        }

        return items
    }

    /// Builds a conversation-wide gallery for `request`, locating the tapped image as `initialIndex`.
    public static func collection(
        for request: ChatImagePreviewRequest,
        in messages: [ChatMessage],
        fallbackSessionKey: String? = nil,
        isApprovedRemote: (URL, String) -> Bool = { _, _ in false }
    ) -> HCImageGalleryCollection {
        var items = collect(
            from: messages,
            fallbackSessionKey: fallbackSessionKey,
            clickedRequest: request,
            isApprovedRemote: isApprovedRemote
        )

        if let matchedIndex = items.firstIndex(where: { $0.id == request.id }) {
            if case let .markdown(data, bitmap, _, _, _) = request {
                items[matchedIndex] = items[matchedIndex].withPreloaded(data: data, bitmap: bitmap)
            }
            return HCImageGalleryCollection(items: items, initialIndex: matchedIndex)
        }

        let fallbackItem = galleryItem(from: request, fallbackSessionKey: fallbackSessionKey)
        items.append(fallbackItem)
        return HCImageGalleryCollection(items: items, initialIndex: items.count - 1)
    }

    public static func resolvedInitialIndex(for itemID: String, in items: [HCImageGalleryItem]) -> Int {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return 0 }
        return index
    }

    public static func clampedIndex(_ index: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(index, 0), count - 1)
    }

    public static func canGoPrevious(currentIndex: Int, count: Int) -> Bool {
        count > 1 && clampedIndex(currentIndex, count: count) > 0
    }

    public static func canGoNext(currentIndex: Int, count: Int) -> Bool {
        count > 1 && clampedIndex(currentIndex, count: count) < count - 1
    }

    public static func pageIndicatorText(currentIndex: Int, count: Int) -> String? {
        guard count > 1 else { return nil }
        let clamped = clampedIndex(currentIndex, count: count)
        return "\(clamped + 1) / \(count)"
    }
}
