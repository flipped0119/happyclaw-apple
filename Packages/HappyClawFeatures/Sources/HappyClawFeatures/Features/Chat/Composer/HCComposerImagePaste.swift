import Foundation
import UniformTypeIdentifiers
import HappyClawFeatureSupport
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Paste into the composer input (#188).
///
/// When the pasteboard carries an image (raw PNG/TIFF/JPEG data or an image file URL) the paste
/// becomes composer attachments and any accompanying text is dropped (a browser "copy image" also
/// puts the image URL on the pasteboard). Pure text pastes are left to the text view.
enum HCComposerImagePastePolicy {
    static let maxAttachments = 10

    enum Decision: Equatable, Sendable {
        /// No image on the pasteboard: let the text view paste normally.
        case pasteText
        /// Attach `images` (already capped to the free slots); `dropped` did not fit.
        case attach(images: [Data], dropped: Int)
        /// Images present but every slot is taken.
        case full
    }

    /// `imageFileURLs` are read with `readFile`; unreadable or non-image files are skipped.
    static func decide(
        imageData: [Data],
        fileURLs: [URL],
        existingAttachmentCount: Int,
        readFile: (URL) -> Data? = { try? Data(contentsOf: $0) }
    ) -> Decision {
        let imageURLs = fileURLs.filter(isImageFile)
        guard !imageData.isEmpty || !imageURLs.isEmpty else { return .pasteText }
        let slots = max(0, maxAttachments - existingAttachmentCount)
        guard slots > 0 else { return .full }
        var images = imageData.filter { !$0.isEmpty }
        for url in imageURLs where images.count < slots {
            if let data = readFile(url), !data.isEmpty { images.append(data) }
        }
        let total = imageData.filter { !$0.isEmpty }.count + imageURLs.count
        let kept = Array(images.prefix(slots))
        guard !kept.isEmpty else { return .pasteText }
        return .attach(images: kept, dropped: max(0, total - kept.count))
    }

    static func isImageFile(_ url: URL) -> Bool {
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image)
    }
}

/// Reads image payloads from the general pasteboard (cross-process IPC: only call on a paste).
@MainActor
enum HCPasteboardImageReader {
    struct Contents {
        var imageData: [Data] = []
        var fileURLs: [URL] = []
    }

    static func read() -> Contents {
        var contents = Contents()
        #if canImport(UIKit)
        let pb = UIPasteboard.general
        if pb.hasImages {
            contents.imageData = (pb.images ?? []).compactMap { $0.pngData() }
        }
        if pb.hasURLs {
            contents.fileURLs = (pb.urls ?? []).filter(\.isFileURL)
        }
        #elseif canImport(AppKit)
        let pb = NSPasteboard.general
        contents.fileURLs = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !contents.fileURLs.contains(where: HCComposerImagePastePolicy.isImageFile) {
            for item in pb.pasteboardItems ?? [] {
                if let data = item.data(forType: .png) ?? item.data(forType: .tiff) {
                    contents.imageData.append(data)
                }
            }
        }
        #endif
        return contents
    }

    static var hasImageContent: Bool {
        #if canImport(UIKit)
        let pb = UIPasteboard.general
        // Flags only: reading `urls` here would trigger the paste-permission prompt whenever the
        // edit menu validates. Non-image URLs fall back to a text paste in `paste(_:)`.
        return pb.hasImages || pb.hasURLs
        #elseif canImport(AppKit)
        let pb = NSPasteboard.general
        if pb.canReadItem(withDataConformingToTypes: [NSPasteboard.PasteboardType.png.rawValue,
                                                       NSPasteboard.PasteboardType.tiff.rawValue]) { return true }
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        return urls.contains(where: HCComposerImagePastePolicy.isImageFile)
        #else
        return false
        #endif
    }
}

extension SceneSession {
    /// Applies a paste decision. Returns false when the text view should paste normally.
    @discardableResult
    func applyComposerImagePaste(_ decision: HCComposerImagePastePolicy.Decision) -> Bool {
        switch decision {
        case .pasteText:
            return false
        case .full:
            store.showToast("单条消息最多附加 \(HCComposerImagePastePolicy.maxAttachments) 张图片")
            return true
        case let .attach(images, dropped):
            // The paste is consumed now; encoding runs off the main actor (RFC-0003 P0-6).
            let targetSessionKey = activeSessionKey
            let generation = store.loginGeneration
            Task {
                var added = 0
                for (index, data) in images.enumerated() {
                    let name = images.count == 1 ? "clipboard.png" : "clipboard-\(index + 1).png"
                    if let attachment = await ChatImageCodec.makeOutgoingAttachmentOffMain(from: data, fileName: name) {
                        addComposerAttachment(attachment, to: targetSessionKey, generation: generation)
                        added += 1
                    }
                }
                if added == 0 {
                    store.showToast("剪贴板图片无法读取")
                } else if dropped > 0 {
                    store.showToast("已粘贴 \(added) 张图片，超出上限的 \(dropped) 张未添加")
                } else {
                    store.showToast(added == 1 ? "已粘贴剪贴板图片" : "已粘贴 \(added) 张图片")
                }
            }
            return true
        }
    }

    /// Reads the general pasteboard and attaches its images. Returns false for text-only content.
    @discardableResult
    func pasteComposerImagesFromPasteboard() -> Bool {
        let contents = HCPasteboardImageReader.read()
        return applyComposerImagePaste(HCComposerImagePastePolicy.decide(
            imageData: contents.imageData,
            fileURLs: contents.fileURLs,
            existingAttachmentCount: composerAttachments.count
        ))
    }
}
