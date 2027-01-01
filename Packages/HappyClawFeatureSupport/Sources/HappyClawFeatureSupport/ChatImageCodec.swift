import Foundation
import HappyClawCore
import HappyClawKit
import ImageIO
import SwiftUI
import HappyClawSession
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Bounded Image Decode Cache (Prevents Repeated Main-Thread Decoding & Jetsam OOM)

public final class ChatImageMemoryCache: @unchecked Sendable {
    public static let shared = ChatImageMemoryCache()
    private let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 80; cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()
    #if canImport(UIKit)
    private var memoryWarningObserver: NSObjectProtocol?
    #endif

    public init() {
        #if canImport(UIKit)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.removeAll()
        }
        #endif
    }

    deinit {
        #if canImport(UIKit)
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        #endif
    }

    public func image(forKey key: String) -> CGImage? { cache.object(forKey: key as NSString) }
    public func store(_ image: CGImage, forKey key: String, byteCost: Int) {
        cache.setObject(image, forKey: key as NSString, cost: max(1, byteCost))
    }
    public func remove(forKey key: String) { cache.removeObject(forKey: key as NSString) }
    public func removeAll() { cache.removeAllObjects() }
}

// CGImage is immutable after ImageIO decoding and can cross tasks safely.
public struct ChatBitmap: @unchecked Sendable {
    public let cgImage: CGImage
    public init(cgImage: CGImage) { self.cgImage = cgImage }
    public var image: Image { Image(decorative: cgImage, scale: 1) }
}

// MARK: - Image Compression & Encoding

public enum ChatImageCodec {
    /// Preserve original photo/screenshot fidelity whenever <= 4 MB and <= 3072px;
    /// gently downscale only very large captures so uploads stay sharp and reliable.
    public static func makeOutgoingAttachment(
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
    public static func makeOutgoingAttachmentOffMain(from rawData: Data, fileName: String? = nil) async -> OutgoingImageAttachment? {
        await OffMainWork.run(priority: .userInitiated) { makeOutgoingAttachment(from: rawData, fileName: fileName) }
    }

    /// Pixel size from the image header, without decoding pixels.
    public static func pixelSize(of source: CGImageSource) -> (width: Int, height: Int)? {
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
    public static func bitmap(from data: Data, cacheKey: String?, maxDimension: Int = 4096) -> ChatBitmap? {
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
    public static func cachedAttachmentBitmap(_ attachment: MessageAttachment) -> ChatBitmap? {
        ChatImageMemoryCache.shared.image(forKey: attachment.contentDigest).map { ChatBitmap(cgImage: $0) }
    }

    public static func attachmentBitmap(_ attachment: MessageAttachment) -> ChatBitmap? {
        let key = attachment.contentDigest
        if let hit = cachedAttachmentBitmap(attachment) { return hit }
        guard let data = attachment.decodedData else { return nil }
        return bitmap(from: data, cacheKey: key, maxDimension: 1600)
    }
}
