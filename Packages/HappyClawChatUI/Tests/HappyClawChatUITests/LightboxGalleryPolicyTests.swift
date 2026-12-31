import CoreGraphics
import Foundation
import Testing
@testable import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit

@Suite("Lightbox gallery policy: collection, privacy boundary, and paging")
struct LightboxGalleryPolicyTests {
    private func makeBitmap() throws -> ChatBitmap {
        let context = try #require(
            CGContext(
                data: nil,
                width: 4,
                height: 4,
                bitsPerComponent: 8,
                bytesPerRow: 16,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        return ChatBitmap(cgImage: try #require(context.makeImage()))
    }

    private func makeImageAttachment(name: String, data: String = "AAAA") -> MessageAttachment {
        MessageAttachment(type: "image", data: data, mimeType: "image/png", name: name)
    }

    @Test("Single image collection disables multi-image navigation and page indicator")
    func singleImageNavigationAndIndicator() {
        let att = makeImageAttachment(name: "only.png")
        let request = ChatImagePreviewRequest.attachment(
            chatJid: "web:s1",
            messageId: "m1",
            attachmentIndex: 0,
            attachment: att
        )
        let message = ChatMessage(
            id: "m1",
            chatJid: "web:s1",
            sender: "user",
            senderName: "Me",
            content: "单张图",
            timestamp: "2026-12-30T10:00:00Z",
            isFromMe: false,
            attachments: [att]
        )

        let collection = HCImageGalleryPolicy.collection(for: request, in: [message])
        #expect(collection.count == 1)
        #expect(collection.initialIndex == 0)
        #expect(!collection.isMultiImage)
        #expect(!collection.canGoPrevious(from: 0))
        #expect(!collection.canGoNext(from: 0))
        #expect(collection.pageIndicatorText(at: 0) == nil)
    }

    @Test("Single message multi-attachment gallery preserves server indices and skips non-image entries")
    func singleMessageMultiAttachmentsPreserveServerIndices() {
        let contextEntry = MessageAttachment(type: "automation_run_context", data: "", mimeType: nil, name: nil)
        let imgA = makeImageAttachment(name: "a.png", data: "AAAA")
        let fileEntry = MessageAttachment(type: "file", data: "", mimeType: "application/pdf", name: "doc.pdf", path: "doc.pdf")
        let unavailableImg = MessageAttachment(type: "image", data: "BBBB", mimeType: "image/png", name: "gone.png", unavailable: true)
        let imgB = makeImageAttachment(name: "b.png", data: "CCCC")

        let collection = HCImageGalleryPolicy.collection(
            forAttachmentIndex: 4,
            chatJid: "web:s1",
            messageId: "m1",
            attachments: [contextEntry, imgA, fileEntry, unavailableImg, imgB]
        )

        #expect(collection.count == 2)
        #expect(collection.initialIndex == 1)
        #expect(collection.isMultiImage)
        #expect(collection.pageIndicatorText(at: 0) == "1 / 2")
        #expect(collection.pageIndicatorText(at: 1) == "2 / 2")
        #expect(collection.canGoPrevious(from: 1))
        #expect(!collection.canGoNext(from: 1))

        if case let .attachment(_, _, idx0, _) = collection.items[0],
           case let .attachment(_, _, idx1, _) = collection.items[1] {
            #expect(idx0 == 1)
            #expect(idx1 == 4)
        } else {
            Issue.record("Expected two attachment gallery items")
        }
    }

    @Test("Cross-message gallery collects Markdown images (prose, table, quote) and attachments in order while skipping code blocks and non-image files")
    func crossMessageMixedGalleryOrderAndFiltering() throws {
        let bitmap = try makeBitmap()
        let imgData = Data([0x89, 0x50, 0x4E, 0x47])
        let att1 = makeImageAttachment(name: "shot1.png", data: "MQ==")
        let att2 = makeImageAttachment(name: "shot2.png", data: "Mg==")

        let markdownBody = """
        正文图：![行内图](shots/inline.png)

        ```markdown
        ![代码块里忽略](shots/in-code.png)
        ```

        行内代码忽略：`![code](shots/inline-code.png)`
        非图片路径忽略：![报告](docs/report.pdf)

        > ![引用图](shots/quoted.png)

        | 前 | 后 |
        | - | - |
        | ![改前](shots/before.png) | ![改后](shots/after.png) |
        """

        let messages: [ChatMessage] = [
            ChatMessage(
                id: "sys-1",
                chatJid: "web:s1",
                sender: "__system__",
                senderName: "",
                content: "![sys](shots/system.png)",
                timestamp: "2026-12-30T10:00:00Z",
                isFromMe: false
            ),
            ChatMessage(
                id: "hidden-1",
                chatJid: "web:s1",
                sender: "user",
                senderName: "Me",
                content: "",
                timestamp: "2026-12-30T10:00:01Z",
                isFromMe: false,
                deliveryStatus: "queued",
                attachments: [makeImageAttachment(name: "queued.png", data: "UQ==")]
            ),
            ChatMessage(
                id: "m1",
                chatJid: "web:s1",
                sender: "assistant",
                senderName: "HappyClaw",
                content: markdownBody,
                timestamp: "2026-12-30T10:00:02Z",
                isFromMe: true
            ),
            ChatMessage(
                id: "m2",
                chatJid: "web:s1",
                sender: "user",
                senderName: "Me",
                content: "两张附件",
                timestamp: "2026-12-30T10:00:03Z",
                isFromMe: false,
                attachments: [att1, att2]
            ),
        ]

        let tappedIdentity = "workspace:shots/before.png"
        let tappedSaveKey = HCImageGalleryPolicy.markdownSaveKey(sessionKey: "web:s1", identity: tappedIdentity)
        let request = ChatImagePreviewRequest.markdown(
            data: imgData,
            bitmap: bitmap,
            identity: tappedIdentity,
            saveKey: tappedSaveKey,
            alt: "改前"
        )

        let collection = HCImageGalleryPolicy.collection(for: request, in: messages)
        #expect(collection.count == 6)
        #expect(collection.initialIndex == 2)
        #expect(collection.pageIndicatorText(at: collection.initialIndex) == "3 / 6")

        let expectedIdentitiesOrNames: [String] = collection.items.map { item in
            switch item {
            case let .markdown(_, _, _, _, _, _, identity, _): identity
            case let .attachment(_, _, _, att): att.name ?? ""
            }
        }
        #expect(expectedIdentitiesOrNames == [
            "workspace:shots/inline.png",
            "workspace:shots/quoted.png",
            "workspace:shots/before.png",
            "workspace:shots/after.png",
            "shot1.png",
            "shot2.png",
        ])

        if case let .markdown(_, _, _, _, preloadedData, preloadedBitmap, _, _) = collection.items[2] {
            #expect(preloadedData == imgData)
            #expect(preloadedBitmap?.cgImage === bitmap.cgImage)
        } else {
            Issue.record("Expected matched markdown item to retain preloaded bytes and bitmap")
        }
    }

    @Test("Unapproved remote URLs are skipped unless explicitly approved or currently clicked")
    func remoteImagePrivacyBoundary() throws {
        let bitmap = try makeBitmap()
        let imgData = Data([1, 2, 3])
        let approvedURL = try #require(URL(string: "https://cdn.example.com/approved.png"))
        let unapprovedURL = try #require(URL(string: "https://tracker.example.com/pixel.png"))
        let clickedRemoteURL = try #require(URL(string: "https://cdn.example.com/clicked.png"))

        let messages: [ChatMessage] = [
            ChatMessage(
                id: "m1",
                chatJid: "web:s1",
                sender: "assistant",
                senderName: "HappyClaw",
                content: """
                ![本地图](shots/local.png)
                ![追踪像素](\(unapprovedURL.absoluteString))
                ![已批准](\(approvedURL.absoluteString))
                ![私有地址](https://127.0.0.1/secret.png)
                ![刚点击](\(clickedRemoteURL.absoluteString))
                """,
                timestamp: "2026-12-30T10:00:00Z",
                isFromMe: true
            ),
        ]

        // 1. Tapping local image skips both unapproved remote URL and clickedRemoteURL (not yet approved)
        let localIdentity = "workspace:shots/local.png"
        let localReq = ChatImagePreviewRequest.markdown(
            data: imgData,
            bitmap: bitmap,
            identity: localIdentity,
            saveKey: HCImageGalleryPolicy.markdownSaveKey(sessionKey: "web:s1", identity: localIdentity),
            alt: "本地图"
        )
        let localCollection = HCImageGalleryPolicy.collection(
            for: localReq,
            in: messages,
            isApprovedRemote: { url, _ in url == approvedURL || url.host == "127.0.0.1" }
        )
        let localIDs = localCollection.items.map { item -> String in
            if case let .markdown(_, _, _, _, _, _, identity, _) = item { return identity }
            return ""
        }
        #expect(localIDs == [
            "workspace:shots/local.png",
            approvedURL.absoluteString,
        ])

        // 2. Tapping an already-loaded remote image includes it in chronological order even if cache check returns false
        let clickedIdentity = clickedRemoteURL.absoluteString
        let clickedReq = ChatImagePreviewRequest.markdown(
            data: imgData,
            bitmap: bitmap,
            identity: clickedIdentity,
            saveKey: HCImageGalleryPolicy.markdownSaveKey(sessionKey: "web:s1", identity: clickedIdentity),
            alt: "刚点击"
        )
        let clickedCollection = HCImageGalleryPolicy.collection(
            for: clickedReq,
            in: messages,
            isApprovedRemote: { url, _ in url == approvedURL }
        )
        let clickedIDs = clickedCollection.items.map { item -> String in
            if case let .markdown(_, _, _, _, _, _, identity, _) = item { return identity }
            return ""
        }
        #expect(clickedIDs == [
            "workspace:shots/local.png",
            approvedURL.absoluteString,
            clickedRemoteURL.absoluteString,
        ])
        #expect(clickedCollection.initialIndex == 2)
    }

    @Test("Index clamping, empty fallback, boundary checks, and duplicate deduplication")
    func edgeCasesAndBoundaries() throws {
        let bitmap = try makeBitmap()
        let attA = makeImageAttachment(name: "a.png", data: "QQ==")
        let attB = makeImageAttachment(name: "b.png", data: "Qg==")
        let itemA = HCImageGalleryItem.attachment(chatJid: "web:1", messageId: "m1", attachmentIndex: 0, attachment: attA)
        let itemB = HCImageGalleryItem.attachment(chatJid: "web:1", messageId: "m1", attachmentIndex: 1, attachment: attB)

        #expect(HCImageGalleryPolicy.clampedIndex(-5, count: 0) == 0)
        #expect(HCImageGalleryPolicy.clampedIndex(10, count: 0) == 0)
        #expect(HCImageGalleryPolicy.clampedIndex(-1, count: 3) == 0)
        #expect(HCImageGalleryPolicy.clampedIndex(99, count: 3) == 2)

        #expect(HCImageGalleryPolicy.resolvedInitialIndex(for: itemB.id, in: [itemA, itemB]) == 1)
        #expect(HCImageGalleryPolicy.resolvedInitialIndex(for: "missing", in: [itemA, itemB]) == 0)
        #expect(HCImageGalleryPolicy.resolvedInitialIndex(for: "missing", in: []) == 0)

        #expect(!HCImageGalleryPolicy.canGoPrevious(currentIndex: 0, count: 0))
        #expect(!HCImageGalleryPolicy.canGoNext(currentIndex: 0, count: 0))
        #expect(!HCImageGalleryPolicy.canGoPrevious(currentIndex: 0, count: 2))
        #expect(HCImageGalleryPolicy.canGoNext(currentIndex: 0, count: 2))
        #expect(HCImageGalleryPolicy.canGoPrevious(currentIndex: 1, count: 2))
        #expect(!HCImageGalleryPolicy.canGoNext(currentIndex: 1, count: 2))

        #expect(HCImageGalleryPolicy.pageIndicatorText(currentIndex: 0, count: 0) == nil)
        #expect(HCImageGalleryPolicy.pageIndicatorText(currentIndex: 0, count: 1) == nil)
        #expect(HCImageGalleryPolicy.pageIndicatorText(currentIndex: -2, count: 4) == "1 / 4")
        #expect(HCImageGalleryPolicy.pageIndicatorText(currentIndex: 1, count: 4) == "2 / 4")
        #expect(HCImageGalleryPolicy.pageIndicatorText(currentIndex: 99, count: 4) == "4 / 4")

        // Duplicate workspace image references across messages collapse to one unique gallery item
        let dupMessages = [
            ChatMessage(id: "m1", chatJid: "web:1", sender: "a", senderName: "A", content: "![1](shots/same.png)", timestamp: "1", isFromMe: true),
            ChatMessage(id: "m2", chatJid: "web:1", sender: "a", senderName: "A", content: "![2](shots/same.png)", timestamp: "2", isFromMe: true),
        ]
        let deduped = HCImageGalleryPolicy.collect(from: dupMessages)
        #expect(deduped.count == 1)

        // Request missing from messages falls back to appending at the end
        let extraReq = ChatImagePreviewRequest.markdown(
            data: Data([9]),
            bitmap: bitmap,
            identity: "workspace:shots/streaming.png",
            saveKey: HCImageGalleryPolicy.markdownSaveKey(sessionKey: "web:1", identity: "workspace:shots/streaming.png"),
            alt: "streaming"
        )
        let appended = HCImageGalleryPolicy.collection(for: extraReq, in: dupMessages)
        #expect(appended.count == 2)
        #expect(appended.initialIndex == 1)
    }
}
