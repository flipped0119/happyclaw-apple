import Foundation
import HappyClawChatUI
import CryptoKit
import ImageIO
import SwiftUI
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Message Attachment Grid & Full-Screen Lightbox

private struct LightboxSelection: Identifiable {
    let index: Int
    let attachment: MessageAttachment
    var id: String { "\(index)::\(attachment.id)" }
}

struct MessageAttachmentsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.chatImagePreviewHandler) private var imagePreviewHandler
    let chatJid: String
    let messageId: String
    let attachments: [MessageAttachment]
    let alignTrailing: Bool

    @State private var selectedLightbox: LightboxSelection?

    private func openLightbox(index: Int, item: MessageAttachment) {
        HCHaptics.light()
        if let imagePreviewHandler {
            imagePreviewHandler.present(.attachment(
                chatJid: chatJid,
                messageId: messageId,
                attachmentIndex: index,
                attachment: item
            ))
        } else {
            selectedLightbox = LightboxSelection(index: index, attachment: item)
        }
    }

    private var indexedImages: [(index: Int, item: MessageAttachment)] {
        attachments.enumerated().compactMap { idx, item in
            item.isImage ? (idx, item) : nil
        }
    }

    var body: some View {
        if !indexedImages.isEmpty {
            Group {
                if indexedImages.count == 1, let single = indexedImages.first {
                    attachmentThumbnail(single.item, attachmentIndex: single.index, maxWidth: 240, maxHeight: 260, fixedSquare: false)
                } else {
                    LazyVGrid(
                        columns: [
                            GridItem(.fixed(114), spacing: 6),
                            GridItem(.fixed(114), spacing: 6),
                        ],
                        alignment: alignTrailing ? .trailing : .leading,
                        spacing: 6
                    ) {
                        ForEach(indexedImages, id: \.index) { pair in
                            attachmentThumbnail(pair.item, attachmentIndex: pair.index, maxWidth: 114, maxHeight: 114, fixedSquare: true)
                        }
                    }
                }
            }
            .hcImageViewerCover(item: $selectedLightbox) { selection in
                ChatImageGalleryLightboxView(
                    collection: HCImageGalleryPolicy.collection(
                        forAttachmentIndex: selection.index,
                        chatJid: chatJid,
                        messageId: messageId,
                        attachments: attachments
                    )
                )
            }
        }
    }

    @ViewBuilder
    private func attachmentThumbnail(
        _ item: MessageAttachment,
        attachmentIndex: Int,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        fixedSquare: Bool
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button {
            openLightbox(index: attachmentIndex, item: item)
        } label: {
            Group {
                if fixedSquare {
                    AttachmentBitmapView(
                        attachment: item, account: store.accountSession, store: store,
                        chatJid: chatJid, messageId: messageId, attachmentIndex: attachmentIndex,
                        contentMode: .fill
                    )
                        .frame(width: maxWidth, height: maxHeight)
                        .clipped()
                } else {
                    AttachmentBitmapView(
                        attachment: item, account: store.accountSession, store: store,
                        chatJid: chatJid, messageId: messageId, attachmentIndex: attachmentIndex,
                        contentMode: .fit, maxWidth: maxWidth, maxHeight: maxHeight
                    )
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(palette.border.opacity(0.75), lineWidth: 0.5))
            .frame(minWidth: 44, minHeight: 44, alignment: alignTrailing ? .trailing : .leading)
            .contentShape(.interaction, Rectangle())
        }
        .buttonStyle(HCTactileButtonStyle(.thumbnail))
        .contextMenu {
            Button {
                openLightbox(index: attachmentIndex, item: item)
            } label: {
                Label("查看高清原图", systemImage: "arrow.up.left.and.arrow.down.right")
            }

            Button {
                HCHaptics.selection()
                let scope = store.taskScope
                let userEpoch = store.sharedData.messageCacheUserEpoch
                Task {
                    let original = await loadOriginalAttachmentBytes(
                        store: store, chatJid: chatJid, messageId: messageId,
                        index: attachmentIndex, attachment: item, expectedUserEpoch: userEpoch
                    )
                    guard scope.isActive, store.sharedData.messageCacheUserEpoch == userEpoch else { return }
                    let bytes = original ?? item.decodedData
                    if let bytes, HCChatImageShareHelper.copyImageDataToPasteboard(bytes) {
                        HCHaptics.success()
                        store.showToast("已复制图片到剪贴板")
                    } else {
                        store.showToast("复制图片失败")
                    }
                }
            } label: {
                Label("复制图片", systemImage: "doc.on.doc")
            }

            if HCPhotoLibrarySaver.isSupported {
                Button {
                    HCHaptics.selection()
                    let userEpoch = store.sharedData.messageCacheUserEpoch
                    Task {
                        await saveAttachmentToPhotos(
                            store: store, chatJid: chatJid, messageId: messageId,
                            index: attachmentIndex, attachment: item,
                            loadedOriginal: nil, expectedUserEpoch: userEpoch
                        )
                    }
                } label: {
                    Label("保存到相册", systemImage: "square.and.arrow.down")
                }
            }

            // Lazy Transferable share: performs zero base64 decode and zero disk I/O during body/menu evaluation,
            // and isolates each message attachment by its own data + content-scoped name.
            ShareLink(
                item: HCShareableImageTransfer(
                    store: store, chatJid: chatJid, messageId: messageId, index: attachmentIndex, attachment: item,
                    suggestedName: HCChatImageShareHelper.contentScopedFileName(
                        identity: "\(chatJid)#\(messageId)#\(attachmentIndex)",
                        ext: item.mimeType?.contains("png") == true ? "png" : "jpg"
                    ).replacingOccurrences(of: ".png", with: "").replacingOccurrences(of: ".jpg", with: "")
                ),
                preview: SharePreview("HappyClaw 图片")
            ) {
                Label("分享图片", systemImage: "square.and.arrow.up")
            }
        }
        .accessibilityLabel("查看高清原图")
    }
}

// MARK: - Composer Pending Image Preview Strip

struct ComposerAttachmentPreviewStrip: View {
    @Environment(\.hcPalette) private var palette
    let attachments: [OutgoingImageAttachment]
    let onRemove: (String) -> Void

    var body: some View {
        if !attachments.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(attachments) { item in
                            ZStack(alignment: .topTrailing) {
                                Group {
                                    AttachmentBitmapView(attachment: item.asMessageAttachment())
                                }
                                .frame(width: 62, height: 62)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(palette.border.opacity(0.85), lineWidth: 0.5)
                                )

                                Button {
                                    onRemove(item.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .hcScaledFont(size: 18)
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color.black.opacity(0.72))
                                }
                                .buttonStyle(.plain)
                                .offset(x: 5, y: -5)
                                .accessibilityLabel("移除图片")
                            }
                            .padding(.top, 5)
                            .padding(.trailing, 4)
                        }
                    }
                    .padding(.horizontal, HCComposerMetrics.contentInset)
                }
                .scrollIndicators(.hidden)

                Text("已添加 \(attachments.count)/10 张图片")
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 16)
            }
            .padding(.top, 8)
        }
    }
}

// MARK: - Native Camera Sheet (iOS)

#if os(iOS)
struct CameraImagePickerSheet: UIViewControllerRepresentable {
    let onCapture: @MainActor (Data) -> Void
    @Environment(\.dismiss) private var dismiss

    @MainActor
    static var isCameraAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, dismiss: dismiss)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onCapture: @MainActor (Data) -> Void
        let dismiss: DismissAction

        init(onCapture: @escaping @MainActor (Data) -> Void, dismiss: DismissAction) {
            self.onCapture = onCapture
            self.dismiss = dismiss
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            let capturedImage = info[.originalImage] as? UIImage
            let onCapture = self.onCapture
            dismiss()
            if let capturedImage {
                // Alma PM-459: encode camera photos off the main thread so the picker dismissal stays smooth.
                Task {
                    let data = await OffMainWork.run(priority: .userInitiated) {
                        capturedImage.jpegData(compressionQuality: 0.9)
                    }
                    if let data { onCapture(data) }
                }
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            dismiss()
        }
    }
}
#endif

struct AttachmentBitmapView: View {
    let attachment: MessageAttachment
    var account: AccountSession? = nil
    var store: AppStore? = nil
    var chatJid: String? = nil
    var messageId: String? = nil
    var attachmentIndex: Int? = nil
    var contentMode: ContentMode = .fill
    var maxWidth: CGFloat? = nil
    var maxHeight: CGFloat? = nil
    @State private var bitmap: ChatBitmap?
    @State private var animatedData: Data?

    @MainActor
    static func loadRefOnlyThumbnailBytes(
        attachment: MessageAttachment,
        account: AccountSession?,
        store: AppStore?,
        chatJid: String?,
        messageId: String?,
        attachmentIndex: Int?
    ) async -> Data? {
        if let store, let chatJid, let messageId, let attachmentIndex {
            return await loadOriginalAttachmentBytes(
                store: store, chatJid: chatJid, messageId: messageId,
                index: attachmentIndex, attachment: attachment
            )
        }
        guard let ref = attachment.ref else { return nil }
        return try? await account?.fetchAttachmentRefCached(ref)
    }

    var body: some View {
        // A cache hit renders in the first frame, so rows re-entering the window don't flash the placeholder.
        let shown = bitmap ?? ChatImageCodec.cachedAttachmentBitmap(attachment)
        Group {
            if let shown {
                if contentMode == .fit {
                    // Preserve exact natural aspect ratio inside (maxWidth, maxHeight), and top-crop
                    // ultra-tall screenshots (`aspect < 0.4`) so they stay legible in chat.
                    let w = CGFloat(shown.cgImage.width)
                    let h = CGFloat(shown.cgImage.height)
                    let layout = Self.fittedLayout(pixelWidth: w, pixelHeight: h, maxWidth: maxWidth ?? 240, maxHeight: maxHeight ?? 260)
                    if layout.cropsToTop {
                        let naturalAspect = w / max(1, h)
                        Color.clear
                            .frame(width: layout.size.width, height: layout.size.height)
                            .overlay(alignment: .top) {
                                HCPlayingImageView(
                                    bitmap: shown,
                                    animatedData: animatedData,
                                    isAnimated: animatedData != nil,
                                    contentMode: .fit
                                )
                                .aspectRatio(naturalAspect, contentMode: .fill)
                            }
                            .clipped()
                    } else {
                        HCPlayingImageView(
                            bitmap: shown,
                            animatedData: animatedData,
                            isAnimated: animatedData != nil,
                            contentMode: .fit
                        )
                        .frame(width: layout.size.width, height: layout.size.height)
                    }
                } else {
                    HCPlayingImageView(
                        bitmap: shown,
                        animatedData: animatedData,
                        isAnimated: animatedData != nil,
                        contentMode: .fill
                    )
                }
            } else {
                Color.secondary.opacity(0.12)
                    .frame(width: 140, height: 100)
                    .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
            }
        }.task(id: "\(attachment.contentDigest)#\(store?.sharedData.messageCacheUserEpoch ?? 0)") {
            let ownerEpoch = store?.sharedData.messageCacheUserEpoch ?? 0
            let scope = store?.taskScope
            if attachment.data.isEmpty, attachment.ref != nil {
                bitmap = nil
                animatedData = nil
                guard let data = await Self.loadRefOnlyThumbnailBytes(
                    attachment: attachment, account: account, store: store,
                    chatJid: chatJid, messageId: messageId, attachmentIndex: attachmentIndex
                ) else { return }
                let decoded = await OffMainWork.run(priority: .userInitiated) { () -> (ChatBitmap?, Data?) in
                    let image = ChatImageCodec.bitmap(from: data, cacheKey: nil, maxDimension: 1600)
                    let moving = HCAnimatedImageDetector.isAnimated(data) ? data : nil
                    return (image, moving)
                }
                guard !Task.isCancelled, scope?.isActive ?? true,
                      (store?.sharedData.messageCacheUserEpoch ?? 0) == ownerEpoch else { return }
                bitmap = decoded.0
                animatedData = decoded.1
                return
            }
            if bitmap == nil, let hit = ChatImageCodec.cachedAttachmentBitmap(attachment) {
                bitmap = hit
                if Self.mayBeAnimatedMime(attachment.mimeType) {
                    let moving = await OffMainWork.run(priority: .utility) { () -> Data? in
                        guard let raw = attachment.decodedData, HCAnimatedImageDetector.isAnimated(raw) else { return nil }
                        return raw
                    }
                    guard !Task.isCancelled, scope?.isActive ?? true,
                          (store?.sharedData.messageCacheUserEpoch ?? 0) == ownerEpoch else { return }
                    animatedData = moving
                } else {
                    animatedData = nil
                }
                return
            }
            animatedData = nil
            let decoded = await OffMainWork.run(priority: .userInitiated) { () -> (ChatBitmap?, Data?) in
                let value = ChatImageCodec.attachmentBitmap(attachment)
                guard Self.mayBeAnimatedMime(attachment.mimeType),
                      let raw = attachment.decodedData,
                      HCAnimatedImageDetector.isAnimated(raw) else {
                    return (value, nil)
                }
                return (value, raw)
            }
            guard !Task.isCancelled, scope?.isActive ?? true,
                  (store?.sharedData.messageCacheUserEpoch ?? 0) == ownerEpoch else { return }
            bitmap = decoded.0
            animatedData = decoded.1
        }
    }

    private nonisolated static func mayBeAnimatedMime(_ mimeType: String?) -> Bool {
        guard let lower = mimeType?.lowercased(), !lower.isEmpty else { return true }
        return lower.contains("gif") || lower.contains("webp") || lower.contains("png")
    }

    static func fittedLayout(
        pixelWidth: CGFloat,
        pixelHeight: CGFloat,
        maxWidth: CGFloat,
        maxHeight: CGFloat
    ) -> HCImageDisplayPolicy.ChatThumbnailLayout {
        HCImageDisplayPolicy.chatThumbnailLayout(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            fallbackWidth: 140,
            fallbackHeight: 100
        )
    }

    static func fittedSize(pixelWidth: CGFloat, pixelHeight: CGFloat, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        fittedLayout(pixelWidth: pixelWidth, pixelHeight: pixelHeight, maxWidth: maxWidth, maxHeight: maxHeight).size
    }
}

@MainActor
func loadOriginalAttachmentBytes(store: AppStore, chatJid: String, messageId: String, index: Int,
                                 attachment: MessageAttachment, expectedUserEpoch: UInt64? = nil) async -> Data? {
    await loadOriginalAttachmentBytesWithPolicy(
        store: store, chatJid: chatJid, messageId: messageId,
        index: index, attachment: attachment, expectedUserEpoch: expectedUserEpoch
    )?.data
}

@MainActor
func loadOriginalAttachmentBytesWithPolicy(store: AppStore, chatJid: String, messageId: String, index: Int,
                                           attachment: MessageAttachment, expectedUserEpoch: UInt64? = nil) async -> (data: Data, cacheable: Bool)? {
    if let account = store.accountSession {
        return await account.loadOriginalAttachmentBytesWithPolicy(
            chatJid: chatJid, messageId: messageId, index: index, attachment: attachment,
            expectedUserEpoch: expectedUserEpoch
        )
    }
    let userEpoch = expectedUserEpoch ?? store.sharedData.messageCacheUserEpoch
    guard attachment.hasOriginal == true, store.taskScope.isActive, !Task.isCancelled,
          store.sharedData.messageCacheUserEpoch == userEpoch else { return nil }
    guard let bytes = await store.loadOriginalAttachment(chatJid: chatJid, messageId: messageId, index: index) else {
        return nil
    }
    guard store.taskScope.isActive, !Task.isCancelled,
          store.sharedData.messageCacheUserEpoch == userEpoch else { return nil }
    return (bytes, true)
}

/// Saves a message attachment once per (message, index): the original when it exists (already
/// loaded or fetched now), otherwise the preview, telling the user when only the preview was saved.
@MainActor
func saveAttachmentToPhotos(store: AppStore, chatJid: String, messageId: String, index: Int,
                            attachment: MessageAttachment, loadedOriginal: Data?,
                            expectedUserEpoch: UInt64? = nil) async {
    let scope = store.taskScope
    let userEpoch = expectedUserEpoch ?? store.sharedData.messageCacheUserEpoch
    let isIdentityValid: @MainActor @Sendable () -> Bool = { [weak store] in
        guard let store else { return false }
        return scope.isActive && store.sharedData.messageCacheUserEpoch == userEpoch
    }
    await HCPhotoLibrarySaver.saveOnce(
        key: HCPhotoLibrarySaver.attachmentKey(messageId, index),
        toast: store.showToast,
        isIdentityValid: isIdentityValid
    ) {
        await HCPhotoLibrarySaver.attachmentSaveBytes(
            loadedOriginal: loadedOriginal, hasOriginal: attachment.hasOriginal == true || attachment.ref != nil,
            previewBase64: attachment.data, isIdentityValid: isIdentityValid
        ) {
            await loadOriginalAttachmentBytes(
                store: store, chatJid: chatJid, messageId: messageId, index: index,
                attachment: attachment, expectedUserEpoch: userEpoch
            )
        }
    }
}

extension HCPhotoLibrarySaver {
    /// Picks the bytes to save: the loaded original, else the fetched original when one exists,
    /// else the preview. `previewOnly` is true when an original exists but could not be obtained.
    @MainActor
    static func attachmentSaveBytes(loadedOriginal: Data?, hasOriginal: Bool, previewBase64: String,
                                    isIdentityValid: (@MainActor () -> Bool)? = nil,
                                    loadOriginal: @MainActor () async -> Data?) async -> (Data?, Bool) {
        if let isIdentityValid, !isIdentityValid() { return (nil, false) }
        var bytes = loadedOriginal
        if bytes == nil, hasOriginal { bytes = await loadOriginal() }
        if let isIdentityValid, !isIdentityValid() { return (nil, false) }
        return (bytes ?? Data(base64Encoded: previewBase64, options: .ignoreUnknownCharacters), bytes == nil && hasOriginal)
    }
}
