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

// MARK: - Image Compression & Encoding

enum ChatImageCodec {
    /// Downscale large photos to keep base64 payloads fast and well within HappyClaw WS/HTTP limits.
    static func makeOutgoingAttachment(
        from rawData: Data,
        fileName: String? = nil,
        maxDimension: CGFloat = 1920,
        jpegQuality: CGFloat = 0.82
    ) -> OutgoingImageAttachment? {
        #if canImport(UIKit)
        guard let image = UIImage(data: rawData) else { return nil }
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
            mimeType: "image/jpeg",
            fileName: fileName
        )
        #else
        return OutgoingImageAttachment(
            data: rawData.base64EncodedString(),
            mimeType: "image/jpeg",
            fileName: fileName
        )
        #endif
    }

    static func swiftUIImage(from data: Data) -> Image? {
        #if canImport(UIKit)
        guard let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
        #elseif canImport(AppKit)
        guard let nsImage = NSImage(data: data) else { return nil }
        return Image(nsImage: nsImage)
        #else
        return nil
        #endif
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

struct MessageAttachmentsView: View {
    @Environment(\.hcPalette) private var palette
    @Namespace private var lightboxNS
    let attachments: [MessageAttachment]
    let alignTrailing: Bool

    @State private var selectedAttachment: MessageAttachment?

    private var imageAttachments: [MessageAttachment] {
        attachments.filter(\.isImage)
    }

    var body: some View {
        if !imageAttachments.isEmpty {
            Group {
                if imageAttachments.count == 1, let single = imageAttachments.first {
                    attachmentThumbnail(single, maxWidth: 240, maxHeight: 220)
                } else {
                    LazyVGrid(
                        columns: [
                            GridItem(.fixed(114), spacing: 6),
                            GridItem(.fixed(114), spacing: 6),
                        ],
                        alignment: alignTrailing ? .trailing : .leading,
                        spacing: 6
                    ) {
                        ForEach(imageAttachments) { item in
                            attachmentThumbnail(item, maxWidth: 114, maxHeight: 114)
                        }
                    }
                }
            }
            .sheet(item: $selectedAttachment) { item in
                ImageAttachmentLightboxView(attachment: item)
                    .hcZoomTransition(sourceID: item.id, in: lightboxNS)
            }
        }
    }

    @ViewBuilder
    private func attachmentThumbnail(_ item: MessageAttachment, maxWidth: CGFloat, maxHeight: CGFloat) -> some View {
        Button {
            selectedAttachment = item
        } label: {
            Group {
                if let data = item.decodedData, let image = ChatImageCodec.swiftUIImage(from: data) {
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
            .hcMatchedZoomSource(id: item.id, in: lightboxNS)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看图片附件")
    }
}

private struct ImageAttachmentLightboxView: View {
    @Environment(\.dismiss) private var dismiss
    let attachment: MessageAttachment

    @State private var zoomScale: CGFloat = 1.0
    @State private var steadyScale: CGFloat = 1.0

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            if let data = attachment.decodedData, let image = ChatImageCodec.swiftUIImage(from: data) {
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
                            zoomScale = min(4.0, max(1.0, steadyScale * value.magnification))
                        }
                        .onEnded { _ in
                            steadyScale = zoomScale
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        if zoomScale > 1.05 {
                            zoomScale = 1.0
                            steadyScale = 1.0
                        } else {
                            zoomScale = 2.2
                            steadyScale = 2.2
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

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color.white.opacity(0.18)))
            }
            .buttonStyle(.plain)
            .padding(16)
            .accessibilityLabel("关闭图片预览")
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
