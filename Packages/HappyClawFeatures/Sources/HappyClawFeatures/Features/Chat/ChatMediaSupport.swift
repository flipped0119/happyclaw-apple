import Foundation
import SwiftUI
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Bounded Image Decode Cache (Prevents Repeated Main-Thread Decoding & Jetsam OOM)

private final class ChatImageMemoryCache: @unchecked Sendable {
    static let shared = ChatImageMemoryCache()

    #if canImport(UIKit)
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 80
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()

    func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: UIImage, forKey key: String, byteCost: Int) {
        cache.setObject(image, forKey: key as NSString, cost: max(1, byteCost))
    }
    #elseif canImport(AppKit)
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 80
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()

    func image(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: NSImage, forKey key: String, byteCost: Int) {
        cache.setObject(image, forKey: key as NSString, cost: max(1, byteCost))
    }
    #endif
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
        let detectedMime = detectImageMime(from: rawData)
        #if canImport(UIKit)
        guard let image = UIImage(data: rawData) else { return nil }
        let longest = max(image.size.width * image.scale, image.size.height * image.scale)
        if rawData.count <= 4 * 1024 * 1024, longest <= maxDimension, let detectedMime {
            return OutgoingImageAttachment(
                data: rawData.base64EncodedString(),
                mimeType: detectedMime,
                fileName: fileName
            )
        }
        let resized = resizeIfNeeded(image, maxDimension: maxDimension)
        if let jpegData = resized.jpegData(compressionQuality: jpegQuality) {
            return OutgoingImageAttachment(
                data: jpegData.base64EncodedString(),
                mimeType: "image/jpeg",
                fileName: fileName
            )
        }
        if let pngData = resized.pngData() {
            return OutgoingImageAttachment(
                data: pngData.base64EncodedString(),
                mimeType: "image/png",
                fileName: fileName
            )
        }
        return nil
        #elseif canImport(AppKit)
        guard let image = NSImage(data: rawData) else { return nil }
        if rawData.count <= 4 * 1024 * 1024, let detectedMime {
            return OutgoingImageAttachment(
                data: rawData.base64EncodedString(),
                mimeType: detectedMime,
                fileName: fileName
            )
        }
        if let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: jpegQuality]) {
            return OutgoingImageAttachment(
                data: jpeg.base64EncodedString(),
                mimeType: "image/jpeg",
                fileName: fileName
            )
        }
        return OutgoingImageAttachment(
            data: rawData.base64EncodedString(),
            mimeType: detectedMime ?? "image/jpeg",
            fileName: fileName
        )
        #else
        return OutgoingImageAttachment(
            data: rawData.base64EncodedString(),
            mimeType: detectedMime ?? "image/jpeg",
            fileName: fileName
        )
        #endif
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

    static func swiftUIImage(from data: Data, cacheKey: String? = nil) -> Image? {
        #if canImport(UIKit)
        if let cacheKey, let hit = ChatImageMemoryCache.shared.image(forKey: cacheKey) {
            return Image(uiImage: hit)
        }
        guard let uiImage = UIImage(data: data) else { return nil }
        if let cacheKey {
            ChatImageMemoryCache.shared.store(uiImage, forKey: cacheKey, byteCost: data.count)
        }
        return Image(uiImage: uiImage)
        #elseif canImport(AppKit)
        if let cacheKey, let hit = ChatImageMemoryCache.shared.image(forKey: cacheKey) {
            return Image(nsImage: hit)
        }
        guard let nsImage = NSImage(data: data) else { return nil }
        if let cacheKey {
            ChatImageMemoryCache.shared.store(nsImage, forKey: cacheKey, byteCost: data.count)
        }
        return Image(nsImage: nsImage)
        #else
        return nil
        #endif
    }

    static func cachedAttachmentImage(_ attachment: MessageAttachment) -> Image? {
        let key = "att:\(attachment.id)"
        #if canImport(UIKit)
        if let hit = ChatImageMemoryCache.shared.image(forKey: key) {
            return Image(uiImage: hit)
        }
        #elseif canImport(AppKit)
        if let hit = ChatImageMemoryCache.shared.image(forKey: key) {
            return Image(nsImage: hit)
        }
        #endif
        guard let data = attachment.decodedData else { return nil }
        return swiftUIImage(from: data, cacheKey: key)
    }

    #if canImport(UIKit)
    private static func resizeIfNeeded(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let targetSize = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }
    #endif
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
    let chatJid: String
    let messageId: String
    let attachments: [MessageAttachment]
    let alignTrailing: Bool

    @State private var selectedLightbox: LightboxSelection?

    private var indexedImages: [(index: Int, item: MessageAttachment)] {
        attachments.enumerated().compactMap { idx, item in
            item.isImage ? (idx, item) : nil
        }
    }

    var body: some View {
        if !indexedImages.isEmpty {
            Group {
                if indexedImages.count == 1, let single = indexedImages.first {
                    attachmentThumbnail(single.item, attachmentIndex: single.index, maxWidth: 240, maxHeight: 220)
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
                            attachmentThumbnail(pair.item, attachmentIndex: pair.index, maxWidth: 114, maxHeight: 114)
                        }
                    }
                }
            }
            #if os(iOS)
            .fullScreenCover(item: $selectedLightbox) { selection in
                ImageAttachmentLightboxView(
                    chatJid: chatJid,
                    messageId: messageId,
                    attachmentIndex: selection.index,
                    attachment: selection.attachment
                )
            }
            #else
            .sheet(item: $selectedLightbox) { selection in
                ImageAttachmentLightboxView(
                    chatJid: chatJid,
                    messageId: messageId,
                    attachmentIndex: selection.index,
                    attachment: selection.attachment
                )
                .frame(minWidth: 640, minHeight: 520)
            }
            #endif
        }
    }

    @ViewBuilder
    private func attachmentThumbnail(
        _ item: MessageAttachment,
        attachmentIndex: Int,
        maxWidth: CGFloat,
        maxHeight: CGFloat
    ) -> some View {
        Button {
            HCHaptics.light()
            selectedLightbox = LightboxSelection(index: attachmentIndex, attachment: item)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let image = ChatImageCodec.cachedAttachmentImage(item) {
                        image
                            .resizable()
                            .scaledToFill()
                    } else {
                        ZStack {
                            palette.surface
                            Image(systemName: "photo")
                                .font(.title3)
                                .foregroundStyle(palette.textMuted)
                        }
                    }
                }
                .frame(maxWidth: maxWidth, minHeight: 84, maxHeight: maxHeight)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.75)
                )

                if item.hasOriginal == true {
                    Text("原图")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.55)))
                        .padding(6)
                }
            }
        }
        .buttonStyle(HCTactileButtonStyle(.thumbnail))
        .contextMenu {
            Button {
                HCHaptics.light()
                selectedLightbox = LightboxSelection(index: attachmentIndex, attachment: item)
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
                        return Data(base64Encoded: item.data)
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

private struct ImageAttachmentLightboxView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let chatJid: String
    let messageId: String
    let attachmentIndex: Int
    let attachment: MessageAttachment

    @State private var zoomScale: CGFloat = 1.0
    @State private var steadyScale: CGFloat = 1.0
    @State private var originalImage: Image?
    @State private var originalRawData: Data?
    @State private var isLoadingOriginal = false

    private var activeShareTransfer: HCShareableImageTransfer {
        let ext = attachment.mimeType?.contains("png") == true ? "png" : "jpg"
        let scoped = HCChatImageShareHelper.contentScopedFileName(
            identity: "lightbox:\(chatJid)#\(messageId)#\(attachmentIndex)",
            ext: ext
        ).replacingOccurrences(of: ".\(ext)", with: "")
        if let originalRawData {
            return HCShareableImageTransfer(data: originalRawData, isPNG: ext == "png", suggestedName: scoped)
        }
        return HCShareableImageTransfer(base64: attachment.data, mimeType: attachment.mimeType, suggestedName: scoped)
    }

    private var displayedImage: Image? {
        originalImage ?? ChatImageCodec.cachedAttachmentImage(attachment)
    }

    private var originalSizeLabel: String? {
        guard let bytes = attachment.originalBytes, bytes > 0 else { return nil }
        if bytes >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
        }
        return "\(max(1, bytes / 1024)) KB"
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            if let image = displayedImage {
                GeometryReader { geo in
                    ScrollView([.horizontal, .vertical], showsIndicators: false) {
                        image
                            .resizable()
                            .scaledToFit()
                            .frame(
                                width: geo.size.width * zoomScale,
                                height: geo.size.height * zoomScale
                            )
                            .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                    }
                }
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            zoomScale = min(5.0, max(1.0, steadyScale * value.magnification))
                        }
                        .onEnded { _ in
                            steadyScale = zoomScale
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.smooth(duration: 0.24, extraBounce: 0)) {
                        if zoomScale > 1.05 {
                            zoomScale = 1.0
                            steadyScale = 1.0
                        } else {
                            zoomScale = 2.4
                            steadyScale = 2.4
                        }
                    }
                }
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

            HStack {
                if isLoadingOriginal {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text(originalSizeLabel.map { "正在加载原图 (\($0))…" } ?? "正在加载原图…")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.white.opacity(0.18)))
                } else if originalImage != nil {
                    Label(originalSizeLabel.map { "已加载原图 · \($0)" } ?? "原图", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.white.opacity(0.18)))
                }

                Spacer()

                HStack(spacing: 10) {
                    Button {
                        let bytes = originalRawData ?? Data(base64Encoded: attachment.data)
                        if let bytes, HCChatImageShareHelper.copyImageDataToPasteboard(bytes) {
                            HCHaptics.success()
                            store.showToast("已复制原图到剪贴板")
                        } else {
                            store.showToast("复制图片失败")
                        }
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .contentShape(Circle())
                            .background(Circle().fill(Color.white.opacity(0.20)))
                    }
                    .buttonStyle(HCTactileButtonStyle(.icon))
                    .accessibilityLabel("复制图片")

                    ShareLink(
                        item: activeShareTransfer,
                        preview: SharePreview("HappyClaw 原图")
                    ) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .contentShape(Circle())
                            .background(Circle().fill(Color.white.opacity(0.20)))
                    }
                    .accessibilityLabel("分享图片")

                    Button {
                        HCHaptics.light()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .contentShape(Circle())
                            .background(Circle().fill(Color.white.opacity(0.20)))
                    }
                    .buttonStyle(HCTactileButtonStyle(.icon))
                    .accessibilityLabel("关闭图片预览")
                }
            }
            .padding(16)
        }
        .task(id: "\(chatJid)#\(messageId)#\(attachmentIndex)") {
            guard attachment.hasOriginal == true else { return }
            let origKey = "orig:\(chatJid)#\(messageId)#\(attachmentIndex)"
            #if canImport(UIKit)
            if let cached = ChatImageMemoryCache.shared.image(forKey: origKey) {
                originalImage = Image(uiImage: cached)
                return
            }
            #elseif canImport(AppKit)
            if let cached = ChatImageMemoryCache.shared.image(forKey: origKey) {
                originalImage = Image(nsImage: cached)
                return
            }
            #endif
            isLoadingOriginal = true
            defer { isLoadingOriginal = false }
            if let data = await store.loadOriginalAttachment(
                chatJid: chatJid,
                messageId: messageId,
                index: attachmentIndex
            ), let decoded = ChatImageCodec.swiftUIImage(from: data, cacheKey: origKey) {
                originalRawData = data
                originalImage = decoded
            }
        }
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
                                    if let data = Data(base64Encoded: item.data, options: .ignoreUnknownCharacters),
                                       let image = ChatImageCodec.swiftUIImage(from: data) {
                                        image
                                            .resizable()
                                            .scaledToFill()
                                    } else {
                                        palette.surface
                                            .overlay(
                                                Image(systemName: "photo")
                                                    .foregroundStyle(palette.textMuted)
                                            )
                                    }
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
                                        .font(.system(size: 18))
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
                    .padding(.horizontal, 14)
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
