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
public enum HCComposerImagePastePolicy {
    public static let maxAttachments = 10

    public enum Decision: Equatable, Sendable {
        /// No image on the pasteboard: let the text view paste normally.
        case pasteText
        /// Attach `images` (already capped to the free slots); `dropped` did not fit.
        case attach(images: [Data], dropped: Int)
        /// Images present but every slot is taken.
        case full
    }

    /// `imageFileURLs` are read with `readFile`; unreadable or non-image files are skipped.
    public static func decide(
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

    public static func isImageFile(_ url: URL) -> Bool {
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image)
    }

    #if canImport(AppKit)
    public static func isPasteShortcut(characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        characters?.lowercased() == "v" && modifiers.subtracting(.capsLock) == .command
    }
    #endif
}

/// Reads image payloads from the general pasteboard (cross-process IPC: only call on a paste).
@MainActor
public enum HCPasteboardImageReader {
    public struct Contents {
        public var imageData: [Data] = []
        public var fileURLs: [URL] = []
    }

    public static func read() -> Contents {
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

    public static var hasImageContent: Bool {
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
