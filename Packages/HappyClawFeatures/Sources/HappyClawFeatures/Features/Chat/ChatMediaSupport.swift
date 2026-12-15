import Foundation
import CryptoKit
import ImageIO
import SwiftUI
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawCore
import HappyClawKit
import HappyClawSession

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Bounded Image Decode Cache (Prevents Repeated Main-Thread Decoding & Jetsam OOM)

final class ChatImageMemoryCache: @unchecked Sendable {
    static let shared = ChatImageMemoryCache()
    private let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 80; cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()
    func image(forKey key: String) -> CGImage? { cache.object(forKey: key as NSString) }
    func store(_ image: CGImage, forKey key: String, byteCost: Int) {
        cache.setObject(image, forKey: key as NSString, cost: max(1, byteCost))
    }
    func removeAll() { cache.removeAllObjects() }
}

// CGImage is immutable after ImageIO decoding and can cross tasks safely.
struct ChatBitmap: @unchecked Sendable {
    let cgImage: CGImage
    var image: Image { Image(decorative: cgImage, scale: 1) }
}

// MARK: - Image Compression & Encoding

enum ChatImageCodec {
    /// Preserve original photo/screenshot fidelity whenever <= 4 MB and <= 3072px;
    /// gently downscale only very large captures so uploads stay sharp and reliable.
    static func makeOutgoingAttachment(
        from rawData: Data,
        fileName: String? = nil,
        maxDimension: CGFloat = 3072,
        jpegQuality: CGFloat = 0.92
    ) -> OutgoingImageAttachment? {
        // RFC-0003 P0-6: read the pixel size from the header and downscale with an ImageIO
        // thumbnail instead of decoding the whole picture into a UIImage and redrawing it.
        // Small images are never decoded at all.
        let detectedMime = detectImageMime(from: rawData)
        guard let source = CGImageSourceCreateWithData(rawData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let size = pixelSize(of: source) else { return nil }
        let longest = CGFloat(max(size.width, size.height))
        if rawData.count <= 4 * 1024 * 1024, longest <= maxDimension, let detectedMime {
            return OutgoingImageAttachment(data: rawData.base64EncodedString(), mimeType: detectedMime, fileName: fileName)
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(min(longest, maxDimension))
        ] as CFDictionary) else { return nil }
        if let jpeg = encode(image, type: "public.jpeg", quality: jpegQuality) {
            return OutgoingImageAttachment(data: jpeg.base64EncodedString(), mimeType: "image/jpeg", fileName: fileName)
        }
        if let png = encode(image, type: "public.png", quality: nil) {
            return OutgoingImageAttachment(data: png.base64EncodedString(), mimeType: "image/png", fileName: fileName)
        }
        return nil
    }

    /// Same as `makeOutgoingAttachment`, run off the main actor (photo picker, camera, paste, drop).
    static func makeOutgoingAttachmentOffMain(from rawData: Data, fileName: String? = nil) async -> OutgoingImageAttachment? {
        await OffMainWork.run(priority: .userInitiated) { makeOutgoingAttachment(from: rawData, fileName: fileName) }
    }

    /// Pixel size from the image header, without decoding pixels.
    static func pixelSize(of source: CGImageSource) -> (width: Int, height: Int)? {
        guard CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    private static func encode(_ image: CGImage, type: String, quality: CGFloat?) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type as CFString, 1, nil) else { return nil }
        let options = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private static func detectImageMime(from data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data.prefix(12))
        if bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 {
            return "image/png"
        }
        if bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46 {
            return "image/gif"
        }
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return "image/webp"
        }
        return nil
    }

    /// `cacheKey: nil` decodes without touching the shared memory cache (for callers with their own).
    static func bitmap(from data: Data, cacheKey: String?, maxDimension: Int = 4096) -> ChatBitmap? {
        if let cacheKey, let hit = ChatImageMemoryCache.shared.image(forKey: cacheKey) { return ChatBitmap(cgImage: hit) }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDimension
              ] as CFDictionary) else { return nil }
        if let cacheKey { ChatImageMemoryCache.shared.store(image, forKey: cacheKey, byteCost: image.bytesPerRow * image.height) }
        return ChatBitmap(cgImage: image)
    }
    /// Memory-cache hit only; cheap enough to call while building a view.
    static func cachedAttachmentBitmap(_ attachment: MessageAttachment) -> ChatBitmap? {
        ChatImageMemoryCache.shared.image(forKey: attachment.contentDigest).map { ChatBitmap(cgImage: $0) }
    }
    static func attachmentBitmap(_ attachment: MessageAttachment) -> ChatBitmap? {
        let key = attachment.contentDigest
        if let hit = cachedAttachmentBitmap(attachment) { return hit }
        guard let data = attachment.decodedData else { return nil }
        return bitmap(from: data, cacheKey: key, maxDimension: 1600)
    }

}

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
                ImageAttachmentLightboxView(
                    chatJid: chatJid,
                    messageId: messageId,
                    attachmentIndex: selection.index,
                    attachment: selection.attachment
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
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if fixedSquare {
                        AttachmentBitmapView(attachment: item, contentMode: .fill)
                            .frame(width: maxWidth, height: maxHeight)
                            .clipped()
                    } else {
                        AttachmentBitmapView(attachment: item, contentMode: .fit, maxWidth: maxWidth, maxHeight: maxHeight)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(palette.border.opacity(0.75), lineWidth: 0.75))

                if item.hasOriginal == true {
                    Text("原图")
                        .hcScaledFont(size: 9, weight: .semibold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.55)))
                        .padding(6)
                }
            }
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
                Task {
                    let bytes: Data? = await {
                        if item.hasOriginal == true,
                           let orig = await store.loadOriginalAttachment(chatJid: chatJid, messageId: messageId, index: attachmentIndex) {
                            return orig
                        }
                        return item.decodedData
                    }()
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
                    Task {
                        await saveAttachmentToPhotos(store: store, chatJid: chatJid, messageId: messageId,
                                                     index: attachmentIndex, attachment: item, loadedOriginal: nil)
                    }
                } label: {
                    Label("保存到相册", systemImage: "square.and.arrow.down")
                }
            }

            // Lazy Transferable share: performs zero base64 decode and zero disk I/O during body/menu evaluation,
            // and isolates each message attachment by its own data + content-scoped name.
            ShareLink(
                item: HCShareableImageTransfer(
                    base64: item.data,
                    mimeType: item.mimeType,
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

struct ImageAttachmentLightboxView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let chatJid: String
    let messageId: String
    let attachmentIndex: Int
    let attachment: MessageAttachment

    @State private var originalImage: Image?
    @State private var thumbnailImage: Image?
    @State private var originalRawData: Data?
    @State private var isLoadingOriginal = false
    @State private var hasAttemptedLoad = false

    init(chatJid: String, messageId: String, attachmentIndex: Int, attachment: MessageAttachment) {
        self.chatJid = chatJid
        self.messageId = messageId
        self.attachmentIndex = attachmentIndex
        self.attachment = attachment
        _thumbnailImage = State(initialValue: ChatImageCodec.cachedAttachmentBitmap(attachment)?.image)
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
        if let originalRawData {
            return HCShareableImageTransfer(data: originalRawData, format: format, suggestedName: scoped)
        }
        return HCShareableImageTransfer(base64: attachment.data, mimeType: attachment.mimeType, suggestedName: scoped)
    }

    private var displayedImage: Image? {
        originalImage ?? thumbnailImage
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
            Color.black.ignoresSafeArea()

            if let image = displayedImage {
                HCZoomableLightboxImage(image: image)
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
        .hcLightboxChrome(status: lightboxStatus, dismiss: { HCHaptics.light(); dismiss() }) {
            Button {
                let bytes = originalRawData ?? attachment.decodedData
                if let bytes, HCChatImageShareHelper.copyImageDataToPasteboard(bytes) {
                    HCHaptics.success()
                    store.showToast(originalRawData != nil ? "已复制原图到剪贴板" : "已复制图片到剪贴板")
                } else {
                    store.showToast("复制图片失败")
                }
            } label: { HCLightboxIconLabel(systemName: "doc.on.doc") }
            .buttonStyle(HCTactileButtonStyle(.icon))
            .accessibilityLabel("复制图片")

            if HCPhotoLibrarySaver.isSupported {
                Button {
                    Task {
                        await saveAttachmentToPhotos(store: store, chatJid: chatJid, messageId: messageId,
                                                     index: attachmentIndex, attachment: attachment, loadedOriginal: originalRawData)
                    }
                } label: { HCLightboxIconLabel(systemName: "square.and.arrow.down") }
                .buttonStyle(HCTactileButtonStyle(.icon))
                .accessibilityLabel("保存到相册")
            }

            ShareLink(item: activeShareTransfer, preview: SharePreview("HappyClaw 原图")) {
                HCLightboxIconLabel(systemName: "square.and.arrow.up")
            }
            .accessibilityLabel("分享图片")
        }
        .onChange(of: store.loginGeneration) { _, _ in dismiss() }
        .task(id: "\(chatJid)#\(messageId)#\(attachmentIndex)") {
            originalImage = nil
            originalRawData = nil
            thumbnailImage = ChatImageCodec.cachedAttachmentBitmap(attachment)?.image
            isLoadingOriginal = false
            hasAttemptedLoad = false
            let scope = store.taskScope
            let thumbnail = await OffMainWork.run(priority: .userInitiated) { ChatImageCodec.attachmentBitmap(attachment) }
            guard scope.isActive else {
                hasAttemptedLoad = true
                return
            }
            if let thumbnail { thumbnailImage = thumbnail.image }
            guard attachment.hasOriginal == true else {
                hasAttemptedLoad = true
                return
            }
            let originalKey = "original:" + store.identityNamespace + ":" + chatJid + ":" + messageId + ":" + String(attachmentIndex)
            if let hit = ChatImageMemoryCache.shared.image(forKey: originalKey) {
                originalImage = ChatBitmap(cgImage: hit).image
            }
            isLoadingOriginal = true
            defer {
                isLoadingOriginal = false
                hasAttemptedLoad = true
            }
            if let data = await store.loadOriginalAttachment(
                chatJid: chatJid,
                messageId: messageId,
                index: attachmentIndex
            ) {
                let bitmap = await OffMainWork.run(priority: .userInitiated) {
                    // Hash/decode away from the main actor; the stable lookup key restores cache hits.
                    let digest = HCHex.lowercase(SHA256.hash(data: data))
                    guard let bitmap = ChatImageCodec.bitmap(from: data, cacheKey: digest) else { return nil as ChatBitmap? }
                    return bitmap
                }
                guard !Task.isCancelled, scope.isActive else { return }
                if let bitmap {
                    ChatImageMemoryCache.shared.store(bitmap.cgImage, forKey: originalKey, byteCost: bitmap.cgImage.bytesPerRow * bitmap.cgImage.height)
                    originalImage = bitmap.image
                }
                originalRawData = data
            }
        }
    }
}

// MARK: - Shared Lightbox Pieces

/// Pinch / double-tap zoomable full-screen image used by every image lightbox.
struct HCZoomableLightboxImage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let image: Image
    @State private var zoomScale: CGFloat = 1.0
    @State private var steadyScale: CGFloat = 1.0

    var body: some View {
        GeometryReader { geo in
            ScrollView([.horizontal, .vertical], showsIndicators: false) {
                image
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width * zoomScale, height: geo.size.height * zoomScale)
                    .frame(minWidth: geo.size.width, minHeight: geo.size.height)
            }
        }
        .gesture(
            MagnifyGesture()
                .onChanged { value in zoomScale = min(5.0, max(1.0, steadyScale * value.magnification)) }
                .onEnded { _ in steadyScale = zoomScale }
        )
        .onTapGesture(count: 2) {
            withAnimation(HCMotion.resolve(HCMotion.zoom, reduceMotion: reduceMotion)) {
                if zoomScale > 1.05 { zoomScale = 1.0; steadyScale = 1.0 } else { zoomScale = 2.4; steadyScale = 2.4 }
            }
        }
    }
}

/// 44pt glass icon used by the lightbox top bar.
struct HCLightboxIconLabel: View {
    let systemName: String
    var body: some View {
        Image(systemName: systemName)
            .hcFont(.body, weight: .semibold)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
            .foregroundStyle(.white)
            .frame(width: HCLightboxLayout.buttonSize, height: HCLightboxLayout.buttonSize)
            .background(.ultraThinMaterial, in: Circle())
            .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
            .contentShape(Circle())
    }
}

enum HCLightboxLayout {
    /// Minimum tap target; the bar sits below the safe area, never in the status bar / Dynamic Island.
    static let buttonSize: CGFloat = 44
    static let barPadding: CGFloat = 12
    /// How long the "loaded original" pill stays before fading.
    static let doneStatusSeconds: Double = 2.5
}

/// Text shown in the bottom pill of an image viewer.
enum HCLightboxStatus: Equatable {
    case loading(String)
    /// Brief confirmation; fades after `HCLightboxLayout.doneStatusSeconds`.
    case done(String)
    /// Persistent caption (Markdown alt text).
    case caption(String)

    var text: String {
        switch self {
        case .loading(let t), .done(let t), .caption(let t): t
        }
    }

    var fadesOut: Bool { if case .done = self { true } else { false } }
}

private struct HCLightboxChrome<Actions: View>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let status: HCLightboxStatus?
    let dismiss: () -> Void
    @ViewBuilder let actions: () -> Actions
    @State private var visibleStatus: HCLightboxStatus?

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack(spacing: 10) {
                    Button(action: dismiss) { HCLightboxIconLabel(systemName: "xmark") }
                        .buttonStyle(HCTactileButtonStyle(.icon))
                        .accessibilityLabel("关闭图片预览")
                        .keyboardShortcut(.cancelAction)
                    Spacer(minLength: 0)
                    actions()
                }
                .padding(.horizontal, HCLightboxLayout.barPadding)
                .padding(.vertical, 8)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ZStack {
                    if let visibleStatus {
                        HStack(spacing: 8) {
                            switch visibleStatus {
                            case .loading: ProgressView().controlSize(.small).tint(.white)
                            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            case .caption: EmptyView()
                            }
                            Text(visibleStatus.text)
                                .hcFont(.meta, weight: .medium)
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .transition(.opacity)
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.bottom, 12)
                .padding(.horizontal, 24)
            }
            .environment(\.colorScheme, .dark)
            .onAppear { visibleStatus = status }
            .task(id: status) {
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) { visibleStatus = status }
                guard let status, status.fadesOut else { return }
                try? await Task.sleep(for: .seconds(HCLightboxLayout.doneStatusSeconds))
                guard !Task.isCancelled else { return }
                withAnimation(HCMotion.resolve(HCMotion.zoom, reduceMotion: reduceMotion)) { visibleStatus = nil }
            }
    }
}

extension View {
    /// Full-screen image viewer chrome: a close button and actions as 44pt glass buttons below
    /// the safe area, and a status pill above the bottom safe area.
    func hcLightboxChrome<Actions: View>(
        status: HCLightboxStatus?,
        dismiss: @escaping () -> Void,
        @ViewBuilder actions: @escaping () -> Actions
    ) -> some View {
        modifier(HCLightboxChrome(status: status, dismiss: dismiss, actions: actions))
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
                ScrollView(.horizontal, showsIndicators: false) {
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
                                        .strokeBorder(palette.border.opacity(0.85), lineWidth: 0.75)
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
            if let image = info[.originalImage] as? UIImage,
               let data = image.jpegData(compressionQuality: 0.9) {
                onCapture(data)
            }
            dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            dismiss()
        }
    }
}
#endif

struct AttachmentBitmapView: View {
    let attachment: MessageAttachment
    var contentMode: ContentMode = .fill
    var maxWidth: CGFloat? = nil
    var maxHeight: CGFloat? = nil
    @State private var bitmap: ChatBitmap?
    var body: some View {
        // A cache hit renders in the first frame, so rows re-entering the window don't flash the placeholder.
        let shown = bitmap ?? ChatImageCodec.cachedAttachmentBitmap(attachment)
        Group {
            if let shown {
                if contentMode == .fit {
                    // Preserve exact natural aspect ratio inside (maxWidth, maxHeight) without expanding
                    // empty padding inside the rounded border.
                    let w = CGFloat(shown.cgImage.width)
                    let h = CGFloat(shown.cgImage.height)
                    let fitSize = Self.fittedSize(pixelWidth: w, pixelHeight: h, maxWidth: maxWidth ?? 240, maxHeight: maxHeight ?? 260)
                    shown.image
                        .resizable()
                        .scaledToFit()
                        .frame(width: fitSize.width, height: fitSize.height)
                } else {
                    shown.image.resizable().scaledToFill()
                }
            } else {
                Color.secondary.opacity(0.12)
                    .frame(width: 140, height: 100)
                    .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
            }
        }.task(id: attachment.contentDigest) {
            if bitmap == nil, let hit = ChatImageCodec.cachedAttachmentBitmap(attachment) { bitmap = hit; return }
            let value = await OffMainWork.run(priority: .userInitiated) { ChatImageCodec.attachmentBitmap(attachment) }
            guard !Task.isCancelled else { return }
            bitmap = value
        }
    }

    static func fittedSize(pixelWidth: CGFloat, pixelHeight: CGFloat, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        guard pixelWidth > 0, pixelHeight > 0, pixelWidth.isFinite, pixelHeight.isFinite else {
            return CGSize(width: min(140, maxWidth), height: min(100, maxHeight))
        }
        let fitScale = min(maxWidth / pixelWidth, maxHeight / pixelHeight)
        // Downscale large images to fit; never upscale normal images, only gently boost tiny icons (<120px).
        let scale = max(pixelWidth, pixelHeight) < 120 ? min(fitScale, 1.5) : min(fitScale, 1.0)
        return CGSize(
            width: max(1, (pixelWidth * scale).rounded()),
            height: max(1, (pixelHeight * scale).rounded())
        )
    }
}

/// Saves a message attachment once per (message, index): the original when it exists (already
/// loaded or fetched now), otherwise the preview, telling the user when only the preview was saved.
@MainActor
private func saveAttachmentToPhotos(store: AppStore, chatJid: String, messageId: String, index: Int,
                                    attachment: MessageAttachment, loadedOriginal: Data?) async {
    await HCPhotoLibrarySaver.saveOnce(key: HCPhotoLibrarySaver.attachmentKey(messageId, index), toast: store.showToast) {
        await HCPhotoLibrarySaver.attachmentSaveBytes(
            loadedOriginal: loadedOriginal, hasOriginal: attachment.hasOriginal == true,
            previewBase64: attachment.data
        ) { await store.loadOriginalAttachment(chatJid: chatJid, messageId: messageId, index: index) }
    }
}

extension HCPhotoLibrarySaver {
    /// Picks the bytes to save: the loaded original, else the fetched original when one exists,
    /// else the preview. `previewOnly` is true when an original exists but could not be obtained.
    @MainActor
    static func attachmentSaveBytes(loadedOriginal: Data?, hasOriginal: Bool, previewBase64: String,
                                    loadOriginal: @MainActor () async -> Data?) async -> (Data?, Bool) {
        var bytes = loadedOriginal
        if bytes == nil, hasOriginal { bytes = await loadOriginal() }
        return (bytes ?? Data(base64Encoded: previewBase64, options: .ignoreUnknownCharacters), bytes == nil && hasOriginal)
    }
}
