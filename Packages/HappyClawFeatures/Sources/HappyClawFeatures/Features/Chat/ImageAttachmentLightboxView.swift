import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import SwiftUI

struct ImageAttachmentLightboxView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let chatJid: String
    let messageId: String
    let attachmentIndex: Int
    let attachment: MessageAttachment

    @State private var originalImage: ChatBitmap?
    @State private var sharpenedImage: ChatBitmap?
    @State private var sharpenedSourceSignature: (hasOriginal: Bool, byteCount: Int)?
    @State private var thumbnailImage: ChatBitmap?
    @State private var originalRawData: Data?
    @State private var isAnimated = false
    @State private var isLoadingOriginal = false
    @State private var hasAttemptedLoad = false
    @State private var ownerUserEpoch: UInt64?
    @State private var chromeHidden = false
    @State private var zoomScale: CGFloat = 1.0
    @State private var dragOffset: CGSize = .zero

    init(chatJid: String, messageId: String, attachmentIndex: Int, attachment: MessageAttachment) {
        self.chatJid = chatJid
        self.messageId = messageId
        self.attachmentIndex = attachmentIndex
        self.attachment = attachment
        _thumbnailImage = State(initialValue: ChatImageCodec.cachedAttachmentBitmap(attachment))
    }

    private var activeShareTransfer: HCShareableImageTransfer {
        let format = originalRawData.map(HCShareableImageTransfer.Format.sniff)
            ?? HCShareableImageTransfer.Format.fromMimeType(attachment.mimeType)
        let ext = format.fileExtension
        let file = HCChatImageShareHelper.contentScopedFileName(
            identity: "lightbox:\(chatJid)#\(messageId)#\(attachmentIndex)",
            ext: ext
        )
        let scoped = file.hasSuffix("." + ext) ? String(file.dropLast(ext.count + 1)) : file
        let scope = store.taskScope
        let boundEpoch = ownerUserEpoch ?? store.sharedData.messageCacheUserEpoch
        if let originalRawData {
            return HCShareableImageTransfer(
                data: originalRawData,
                format: format,
                suggestedName: scoped,
                isIdentityValid: { [weak store] in
                    guard let store else { return false }
                    return scope.isActive && store.sharedData.messageCacheUserEpoch == boundEpoch
                }
            )
        }
        return HCShareableImageTransfer(
            base64: attachment.data,
            mimeType: attachment.mimeType,
            suggestedName: scoped,
            isIdentityValid: { [weak store] in
                guard let store else { return false }
                return scope.isActive && store.sharedData.messageCacheUserEpoch == boundEpoch
            }
        ) { [weak store] in
            guard let store, scope.isActive, store.sharedData.messageCacheUserEpoch == boundEpoch else { return nil }
            return await loadOriginalAttachmentBytes(
                store: store, chatJid: chatJid, messageId: messageId,
                index: attachmentIndex, attachment: attachment, expectedUserEpoch: boundEpoch
            )
        }
    }

    private var displayedImage: ChatBitmap? {
        sharpenedImage ?? originalImage ?? thumbnailImage
    }

    private var showsChrome: Bool {
        HCLightboxInteractionPolicy.shouldShowChrome(
            manuallyHidden: chromeHidden,
            zoomScale: zoomScale,
            dragHeight: dragOffset.height
        )
    }

    private struct SharpenKey: Equatable {
        let isZoomed: Bool
        let hasOriginal: Bool
        let sourceByteCount: Int
    }

    private var sharpenKey: SharpenKey {
        let sourceData = originalRawData ?? attachment.decodedData
        return SharpenKey(
            isZoomed: HCLightboxInteractionPolicy.shouldSharpenForZoom(zoomScale: zoomScale),
            hasOriginal: originalRawData != nil,
            sourceByteCount: sourceData?.count ?? 0
        )
    }

    private var originalSizeLabel: String? {
        guard let bytes = attachment.originalBytes, bytes > 0 else { return nil }
        if bytes >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
        }
        return "\(max(1, bytes / 1024)) KB"
    }

    /// Original-image state for the bottom status pill (fades out once the original is in).
    private var lightboxStatus: HCLightboxStatus? {
        if isLoadingOriginal {
            return .loading(originalSizeLabel.map { "正在加载原图 · \($0)" } ?? "正在加载原图…")
        }
        if originalImage != nil {
            return .done(originalSizeLabel.map { "已加载原图 · \($0)" } ?? "已加载原图")
        }
        return nil
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(HCLightboxInteractionPolicy.backdropOpacity(forDragHeight: dragOffset.height))
                .ignoresSafeArea()
                .onTapGesture {
                    chromeHidden.toggle()
                }

            if let image = displayedImage {
                HCZoomableLightboxImage(
                    bitmap: image,
                    animatedData: isAnimated ? originalRawData : nil,
                    isAnimated: isAnimated,
                    onSingleTap: { chromeHidden.toggle() },
                    onZoomScaleChanged: { zoomScale = $0 },
                    onPullDismissChanged: { dragOffset = $0 },
                    onPullDismissEnded: { offset, velocity in
                        if HCLightboxInteractionPolicy.shouldDismiss(translationY: offset.height, velocityY: velocity.y) {
                            HCHaptics.light()
                            dismiss()
                        } else {
                            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                                dragOffset = .zero
                            }
                        }
                    }
                )
                .scaleEffect(HCLightboxInteractionPolicy.contentScale(forDragHeight: dragOffset.height))
                .offset(dragOffset)
            } else if !hasAttemptedLoad || isLoadingOriginal {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.7))
                    Text("无法预览该图片")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

        }
        .hcLightboxChrome(
            status: lightboxStatus,
            isChromeVisible: showsChrome,
            dismiss: { HCHaptics.light(); dismiss() }
        ) {
            Button {
                let boundEpoch = ownerUserEpoch ?? store.sharedData.messageCacheUserEpoch
                guard store.taskScope.isActive, store.sharedData.messageCacheUserEpoch == boundEpoch else { return }
                let bytes = originalRawData ?? attachment.decodedData
                if let bytes, HCChatImageShareHelper.copyImageDataToPasteboard(bytes) {
                    HCHaptics.success()
                    store.showToast(originalRawData != nil ? "已复制原图到剪贴板" : "已复制图片到剪贴板")
                } else {
                    store.showToast("复制图片失败")
                }
            } label: { HCLightboxIconLabel(systemName: "doc.on.doc") }
            .hcLightboxGlassButtonStyle()
            .accessibilityLabel("复制图片")

            if HCPhotoLibrarySaver.isSupported {
                Button {
                    let boundEpoch = ownerUserEpoch ?? store.sharedData.messageCacheUserEpoch
                    Task {
                        await saveAttachmentToPhotos(
                            store: store, chatJid: chatJid, messageId: messageId,
                            index: attachmentIndex, attachment: attachment,
                            loadedOriginal: originalRawData, expectedUserEpoch: boundEpoch
                        )
                    }
                } label: { HCLightboxIconLabel(systemName: "square.and.arrow.down") }
                .hcLightboxGlassButtonStyle()
                .accessibilityLabel("保存到相册")
            }

            ShareLink(item: activeShareTransfer, preview: SharePreview("HappyClaw 原图")) {
                HCLightboxIconLabel(systemName: "square.and.arrow.up")
            }
            .hcLightboxGlassButtonStyle()
            .accessibilityLabel("分享图片")
        }
        .presentationBackground(.clear)
        .onChange(of: store.loginGeneration) { _, _ in
            originalImage = nil
            sharpenedImage = nil
            originalRawData = nil
            thumbnailImage = nil
            dismiss()
        }
        .onChange(of: store.currentUser?.id) { _, _ in
            if let ownerUserEpoch, store.sharedData.messageCacheUserEpoch != ownerUserEpoch {
                originalImage = nil
                sharpenedImage = nil
                originalRawData = nil
                thumbnailImage = nil
                dismiss()
            }
        }
        .task(id: sharpenKey) {
            guard !isAnimated else { return }
            if sharpenKey.isZoomed {
                let hasOriginal = originalRawData != nil
                guard let data = originalRawData ?? attachment.decodedData else { return }
                let sig = (hasOriginal: hasOriginal, byteCount: data.count)
                if let existing = sharpenedSourceSignature,
                   existing.hasOriginal == sig.hasOriginal,
                   existing.byteCount == sig.byteCount {
                    return
                }
                let baseW = originalImage?.cgImage.width ?? thumbnailImage?.cgImage.width ?? 0
                let baseH = originalImage?.cgImage.height ?? thumbnailImage?.cgImage.height ?? 0
                let hiRes = await OffMainWork.run(priority: .userInitiated) {
                    ChatImageCodec.bitmap(
                        from: data,
                        cacheKey: nil,
                        maxDimension: HCLightboxInteractionPolicy.sharpenedMaxDimension
                    )
                }
                guard !Task.isCancelled else { return }
                // Discard superseded thumbnail sharpen if full original bytes arrived mid-decode.
                if !hasOriginal, originalRawData != nil { return }
                if hasOriginal, originalRawData?.count != data.count { return }
                if let hiRes, (hiRes.cgImage.width > baseW || hiRes.cgImage.height > baseH) {
                    sharpenedImage = hiRes
                } else {
                    sharpenedImage = nil
                }
                sharpenedSourceSignature = sig
            } else if sharpenedImage != nil || sharpenedSourceSignature != nil {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                sharpenedImage = nil
                sharpenedSourceSignature = nil
            }
        }
        .task(id: "\(chatJid)#\(messageId)#\(attachmentIndex)") {
            let capturedEpoch = store.sharedData.messageCacheUserEpoch
            ownerUserEpoch = capturedEpoch
            originalImage = nil
            sharpenedImage = nil
            sharpenedSourceSignature = nil
            originalRawData = nil
            isAnimated = false
            thumbnailImage = ChatImageCodec.cachedAttachmentBitmap(attachment)
            isLoadingOriginal = false
            hasAttemptedLoad = false
            let scope = store.taskScope
            let needsOriginal = attachment.hasOriginal == true || attachment.ref != nil
            let decodedThumb = await OffMainWork.run(priority: .userInitiated) { () -> (ChatBitmap?, Data?, Bool) in
                let thumb = ChatImageCodec.attachmentBitmap(attachment)
                let raw = !needsOriginal ? attachment.decodedData : nil
                let moving = raw.map { MarkdownImageStore.detectAnimatedImage($0) } ?? false
                return (thumb, raw, moving)
            }
            guard scope.isActive, store.sharedData.messageCacheUserEpoch == capturedEpoch else {
                hasAttemptedLoad = true
                return
            }
            if let thumbnail = decodedThumb.0 { thumbnailImage = thumbnail }
            guard needsOriginal else {
                originalRawData = decodedThumb.1
                isAnimated = decodedThumb.2
                hasAttemptedLoad = true
                return
            }
            let userTag = store.currentUser?.id ?? ""
            let originalKey = "original:\(store.identityNamespace):\(userTag):\(chatJid):\(messageId):\(attachmentIndex)"
            if let hit = ChatImageMemoryCache.shared.image(forKey: originalKey) {
                originalImage = ChatBitmap(cgImage: hit)
            }
            isLoadingOriginal = true
            defer {
                isLoadingOriginal = false
                hasAttemptedLoad = true
            }
            if let loaded = await loadOriginalAttachmentBytesWithPolicy(
                store: store, chatJid: chatJid, messageId: messageId,
                index: attachmentIndex, attachment: attachment, expectedUserEpoch: capturedEpoch
            ) {
                let data = loaded.data
                let cacheable = loaded.cacheable
                let decoded = await OffMainWork.run(priority: .userInitiated) { () -> (ChatBitmap?, Bool) in
                    let bitmap = ChatImageCodec.bitmap(
                        from: data,
                        cacheKey: nil,
                        maxDimension: HCLightboxInteractionPolicy.pageMaxDimension
                    )
                    let moving = MarkdownImageStore.detectAnimatedImage(data)
                    return (bitmap, moving)
                }
                guard !Task.isCancelled, scope.isActive,
                      store.sharedData.messageCacheUserEpoch == capturedEpoch else { return }
                if !cacheable {
                    ChatImageMemoryCache.shared.remove(forKey: originalKey)
                }
                if let bitmap = decoded.0 {
                    if cacheable {
                        ChatImageMemoryCache.shared.store(bitmap.cgImage, forKey: originalKey, byteCost: bitmap.cgImage.bytesPerRow * bitmap.cgImage.height)
                    }
                    originalImage = bitmap
                    sharpenedImage = nil
                    sharpenedSourceSignature = nil
                }
                originalRawData = data
                isAnimated = decoded.1
            }
        }
    }
}
